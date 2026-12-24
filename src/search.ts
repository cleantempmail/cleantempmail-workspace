// 全文搜索：SQLite FTS5 + 中日韩文字按字切分
// unicode61 分词器会把一整串中文当成一个词，搜"简历"匹配不到"简历与作品集"。
// 所以写入和查询前都在每个 CJK 字两边加空格，查询时用短语匹配保证相邻。
import type { Env } from "./env";

const CJK = /([぀-ヿ㐀-䶿一-鿿豈-﫿가-힯ｦ-ﾟ])/g;
const HAS_CJK = new RegExp(CJK.source);
export const ftsText = (s: string | null | undefined) => (s ?? "").replace(CJK, " $1 ").replace(/\s+/g, " ").trim();

const BODY_LIMIT = 20000;

// 返回语句，由调用方和其他写入合并成一个 batch（免费版每次调用最多 50 次 D1 查询）
export function ftsStatement(env: Env, rowid: number, m: { subject: string; people: string; body: string }): D1PreparedStatement {
  return env.DB.prepare("INSERT OR REPLACE INTO messages_fts (rowid, subject, people, body) VALUES (?, ?, ?, ?)").bind(
    rowid,
    ftsText(m.subject),
    ftsText(m.people),
    ftsText(m.body.slice(0, BODY_LIMIT)),
  );
}

// 附件名和正文放在一起搜索。下划线等分隔符换成空格，"报价单_2026.pdf" 搜 "2026" 也能找到
export function withFiles(body: string, files: { filename: string; inline?: boolean }[] | undefined): string {
  const names = (files ?? []).filter((f) => !f.inline).map((f) => f.filename.replace(/[_\-.]+/g, " ").trim()).filter(Boolean);
  return names.length ? `${names.join(" ")}\n${body}` : body;
}

export function peopleText(...parts: (string | null | undefined)[]): string {
  return parts.filter(Boolean).join(" ").replace(/[<>"\[\]{}]/g, " ");
}

// 至少有一个字母、数字或中日韩文字。纯标点（"-"、"–"）在 FTS5 里分词后什么都不剩，
// 和其他词用 AND 连起来会让整个查询一条都匹配不到，所以直接丢掉
const HAS_WORD = /[\p{L}\p{N}]/u;

// 把一个词变成 FTS5 查询片段
function ftsTerm(term: string): string | null {
  const t = term.replace(/["*^:()]/g, " ").trim();
  if (!t || !HAS_WORD.test(t)) return null;
  if (HAS_CJK.test(t)) return `"${ftsText(t)}"`;
  // 英文/数字：前缀匹配，每个单词都要出现
  const words = t
    .split(/\s+/)
    .filter((w) => HAS_WORD.test(w))
    .map((w) => `"${w}"*`);
  return words.length ? words.join(" ") : null;
}

// 和 SQLite 的 lower() 一致：只转换 ASCII 字母（LIKE 的大小写不敏感也只针对 ASCII）
const asciiLower = (s: string) => s.replace(/[A-Z]/g, (ch) => ch.toLowerCase());

export interface ParsedSearch {
  fts: string | null; // FTS5 MATCH 表达式
  where: string[]; // 作用在 messages 表上的附加条件
  args: unknown[];
  scope: "live" | "trash" | "spam" | "all";
  folder: "inbox" | "sent" | null;
  text: string; // 原始的自由文本（用于高亮）
}

// 支持：from: to: subject: has:attachment is:unread is:starred in:inbox|sent|trash|spam|archive before: after: "短语"
export function parseSearch(q: string): ParsedSearch {
  const out: ParsedSearch = { fts: null, where: [], args: [], scope: "live", folder: null, text: "" };
  const free: string[] = [];
  const re = /(\w+):("([^"]*)"|\S+)|"([^"]+)"|(\S+)/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(q))) {
    const [, key, , quotedVal, phrase, word] = m;
    const val = (quotedVal ?? m[2] ?? "").trim();
    if (key) {
      const k = key.toLowerCase();
      const v = val.toLowerCase();
      // 用 instr 而不是 LIKE：D1 的 LIKE 模式最长 50 字节，长一点的地址或主题会直接报错；instr 也不会把 % _ 当通配符
      // （地址入库时已经转成小写，用 v；显示名和主题与原来的 LIKE 一样只忽略 ASCII 大小写）
      if (k === "from") (out.where.push("(instr(lower(from_addr), ?) > 0 OR instr(lower(from_name), ?) > 0)"), out.args.push(v, asciiLower(val)));
      else if (k === "to") (out.where.push("(instr(lower(to_addrs), ?) > 0 OR instr(lower(cc_addrs), ?) > 0 OR instr(lower(mailbox), ?) > 0)"), out.args.push(v, v, v));
      else if (k === "subject") (out.where.push("instr(lower(subject), ?) > 0"), out.args.push(asciiLower(val)));
      else if (k === "has" && /^(attachment|附件|file)$/.test(v)) out.where.push("has_attachments = 1");
      else if (k === "is" && /^(unread|未读)$/.test(v)) out.where.push("folder = 'inbox' AND is_read = 0");
      else if (k === "is" && /^(starred|星标)$/.test(v)) out.where.push("starred = 1");
      else if (k === "in" && /^(trash|废纸篓|垃圾箱|回收站)$/.test(v)) out.scope = "trash";
      else if (k === "in" && /^(spam|垃圾邮件)$/.test(v)) out.scope = "spam";
      else if (k === "in" && /^(all|全部)$/.test(v)) out.scope = "all";
      else if (k === "in" && /^(sent|已发送)$/.test(v)) out.folder = "sent";
      else if (k === "in" && /^(inbox|收件箱)$/.test(v)) out.folder = "inbox";
      else if (k === "in" && /^(archive|归档)$/.test(v)) out.where.push("archived = 1");
      else if ((k === "before" || k === "after") && !Number.isNaN(Date.parse(val))) {
        out.where.push(`created_at ${k === "before" ? "<" : ">="} ?`);
        out.args.push(Math.floor(Date.parse(val) / 1000));
      } else free.push(m[0]); // 不认识的 key:value 当普通文本
    } else free.push(phrase ?? word ?? "");
  }
  out.text = free.join(" ").trim();
  const terms = free.map(ftsTerm).filter(Boolean) as string[];
  if (terms.length) out.fts = terms.join(" AND ");
  return out;
}

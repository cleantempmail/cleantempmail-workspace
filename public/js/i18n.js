// 界面翻译：英文模式下，把应用自身的界面文字（不含邮件内容）替换成英文。
// 采用运行时翻译：监听 DOM 变化，按词典替换文本节点和 title / placeholder / aria-label。
import { lang } from "./util.js";

let EXACT = null;
let PATTERNS = [];
const HAS_CJK = /[㐀-鿿]/;
// 邮件内容、人名、主题等用户数据不翻译
// .u：其他地方出现的用户数据（标签名、模板名、备注、写信窗口里的主题等）
const SKIP = ".msg-body, .row-subject, .row-snippet, .editor-area, .thread-subject, .ai-body, .msg-snippet, .sugg, .chip-addr, .att-name, .lb-name, .addr-main b, .msg-name, .row-from, .dc-title b, .u, code, kbd, [data-no-i18n]";
const ATTRS = ["title", "placeholder", "aria-label", "data-placeholder"];

function tr(value) {
  if (!value || !HAS_CJK.test(value)) return null;
  const t = value.trim();
  let out = EXACT[t];
  if (out === undefined) {
    for (const [re, rep] of PATTERNS) {
      re.lastIndex = 0;
      if (re.test(t)) {
        re.lastIndex = 0;
        out = t.replace(re, rep);
        break;
      }
    }
  }
  if (out === undefined || out === t) return null;
  return value.replace(t, out);
}

function skipped(el) {
  const skip = el.closest(SKIP);
  if (!skip) return false;
  const allow = el.closest(".i18n");
  return !(allow && skip.contains(allow));
}

function translateNode(node) {
  const out = tr(node.nodeValue);
  if (out !== null) node.nodeValue = out;
}

function translateText(node) {
  const p = node.parentElement;
  if (!p || skipped(p) || p.closest(NO_TEXT)) return;
  translateNode(node);
}

function translateAttrs(el) {
  if (!el.closest || skipped(el)) return;
  translateAttrsOf(el);
}

function translateAttrsOf(el) {
  for (const a of ATTRS) {
    const v = el.getAttribute?.(a);
    if (!v) continue;
    const out = tr(v);
    if (out !== null) el.setAttribute(a, out);
  }
}

// 遍历时整棵跳过不翻译的子树（邮件正文、用户数据……），不再逐个节点向上查 closest(SKIP)。
// 不翻译的子树里标了 .i18n 的部分（例如正文区域里的“已阻止远程图片”提示）单独再翻译
const NO_TEXT = "script, style, textarea";
function walkTree(root) {
  const nested = [];
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
    acceptNode(n) {
      if (n.nodeType !== Node.ELEMENT_NODE) return NodeFilter.FILTER_ACCEPT;
      if (n.matches(NO_TEXT)) return NodeFilter.FILTER_REJECT;
      if (!n.classList.contains("i18n") && n.matches(SKIP)) {
        for (const x of n.querySelectorAll(".i18n")) {
          // 只取最外层的：更里面的会在翻译外层时一起处理
          const outer = x.parentElement.closest(".i18n");
          if (!outer || !n.contains(outer)) nested.push(x);
        }
        return NodeFilter.FILTER_REJECT;
      }
      return NodeFilter.FILTER_ACCEPT;
    },
  });
  translateAttrsOf(root);
  let n;
  while ((n = walker.nextNode())) {
    if (n.nodeType === Node.TEXT_NODE) translateNode(n);
    else translateAttrsOf(n);
  }
  nested.forEach(walkTree);
}

function translateTree(root) {
  if (root.nodeType === Node.TEXT_NODE) return translateText(root);
  if (root.nodeType !== Node.ELEMENT_NODE) return;
  // 新插入的节点本身就在不翻译的区域里：只处理其中标了 .i18n 的部分
  if (root.closest(NO_TEXT)) return;
  if (skipped(root)) {
    for (const x of root.querySelectorAll(".i18n")) if (!x.parentElement.closest(".i18n") || !root.contains(x.parentElement.closest(".i18n"))) walkTree(x);
    return;
  }
  walkTree(root);
}

function translateTitle() {
  // "(3) 收件箱 · CleanTempMail Workspace"
  const m = document.title.match(/^(\(\d+\) )?(.*?)( · CleanTempMail Workspace)$/);
  if (!m || !HAS_CJK.test(m[2])) return;
  const out = tr(m[2]);
  if (out !== null) document.title = `${m[1] ?? ""}${out}${m[3]}`;
}

// Service Worker 读不到 localStorage：把界面语言另存一份到 Cache Storage，推送通知按它选择语言（见 sw.js）
export function shareLangWithSW(l = lang()) {
  try {
    self.caches?.open("cfm-meta").then((c) => c.put("/__cfm/lang", new Response(l)), () => {});
  } catch {}
}

export async function initI18n() {
  const l = lang();
  document.documentElement.lang = l === "en" ? "en" : "zh-CN";
  shareLangWithSW(l);
  if (l !== "en") return;
  try {
    const dict = await import("./i18n-dict.js");
    EXACT = dict.EXACT;
    PATTERNS = dict.PATTERNS;
  } catch (e) {
    console.warn("i18n dictionary missing", e);
    return;
  }
  translateTree(document.body);
  translateTitle();
  new MutationObserver((muts) => {
    for (const m of muts) {
      if (m.type === "childList") m.addedNodes.forEach(translateTree);
      else if (m.type === "characterData") translateText(m.target);
      else if (m.type === "attributes") translateAttrs(m.target);
    }
  }).observe(document.body, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ATTRS });
  const title = document.querySelector("title");
  if (title) new MutationObserver(translateTitle).observe(title, { childList: true, characterData: true, subtree: true });
}

// 给 confirm()/toast 之类直接用字符串的地方用
export const t = (s) => (EXACT ? tr(s) ?? s : s);

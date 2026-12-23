// 正文编辑器。运行在应用自己的脚本环境里（邮件内容带进来的脚本一律不执行）。
// 过滤规则和网页版 public/js/editor.js 一致：两边互相打开草稿时内容相同
(() => {
  const ALLOWED = new Set("a b strong i em u s strike del br p div span ul ol li blockquote h1 h2 h3 h4 pre code hr sub sup small font table thead tbody tfoot tr td th caption img center".split(" "));
  const DROP = new Set("script style iframe object embed head meta link form input button textarea select svg math template noscript title base frame frameset video audio canvas".split(" "));
  const STYLES = new Set("color background-color font-weight font-style text-decoration text-align font-size font-family line-height margin margin-left padding padding-left border-left list-style-type width max-width vertical-align".split(" "));
  const ATTRS = new Set("alt title colspan rowspan align width height color face size valign cellpadding cellspacing border".split(" "));
  const IMG = /^(data:image\/(png|jpe?g|gif|webp);|\/api\/messages\/[\w-]+\/attachments\/\d+(\?inline=1)?$|\/api\/img\?[\w=&%.~-]+$)/i;

  const cleanStyle = (style) =>
    style.split(";").map((d) => d.trim()).filter((d) => {
      const [prop, ...rest] = d.split(":");
      return prop && STYLES.has(prop.trim().toLowerCase()) && !/url\s*\(|expression|javascript:|@import|behavior/.test(rest.join(":").toLowerCase());
    }).join("; ");

  function clean(node) {
    for (const child of [...node.childNodes]) {
      if (child.nodeType === Node.COMMENT_NODE) { child.remove(); continue; }
      if (child.nodeType !== Node.ELEMENT_NODE) continue;
      const tag = child.tagName.toLowerCase();
      if (DROP.has(tag)) { child.remove(); continue; }
      clean(child);
      if (!ALLOWED.has(tag)) { child.replaceWith(...child.childNodes); continue; }
      for (const attr of [...child.attributes]) {
        const name = attr.name.toLowerCase();
        const val = attr.value;
        let keep = false;
        if (name === "href" && tag === "a") keep = /^(https?:|mailto:)/i.test(val.trim());
        else if (name === "src" && tag === "img") keep = IMG.test(val.trim());
        else if (name === "style") {
          const s = cleanStyle(val);
          if (s) { child.setAttribute("style", s); continue; }
        } else keep = ATTRS.has(name) || (name === "class" && /^(signature|cfm-quote|cfm-quote-head)$/.test(val));
        if (!keep) child.removeAttribute(attr.name);
      }
      if (tag === "a") { child.setAttribute("target", "_blank"); child.setAttribute("rel", "noopener noreferrer"); }
    }
  }
  const sanitize = (html) => {
    const doc = new DOMParser().parseFromString(`<!doctype html><body>${html}`, "text/html"); // 惰性文档：图片不会加载
    clean(doc.body);
    return doc.body.innerHTML;
  };

  const area = document.getElementById("area");
  const post = (m) => webkit.messageHandlers.editor.postMessage(m);
  document.execCommand("defaultParagraphSeparator", false, "p");
  document.execCommand("styleWithCSS", false, false);

  const quote = () => area.querySelector(".cfm-quote");
  const signature = () => area.querySelector(".signature");
  // 用户自己写的部分是不是空的（不算签名和引用）
  const blank = () => {
    const copy = area.cloneNode(true);
    copy.querySelectorAll(".signature, .cfm-quote").forEach((n) => n.remove());
    return !copy.textContent.trim() && !copy.querySelector("img");
  };
  const changed = () => {
    area.classList.toggle("blank", blank());
    post({ type: "change", blank: blank() });
  };
  const state = () => {
    const on = (c) => { try { return document.queryCommandState(c); } catch { return false; } };
    post({ type: "state", bold: on("bold"), italic: on("italic"), underline: on("underline"), list: on("insertUnorderedList") });
  };
  // 把内容放在开头：签名和引用前面
  const prepend = (html) => {
    while (area.firstElementChild && !area.firstElementChild.matches(".signature, .cfm-quote") && !area.firstElementChild.textContent.trim() && !area.firstElementChild.querySelector("img")) area.firstElementChild.remove();
    const box = document.createElement("div");
    box.innerHTML = sanitize(html) + "<p><br></p>";
    area.prepend(...box.childNodes);
    changed();
  };

  window.cfmEditor = {
    set(html) {
      area.innerHTML = sanitize(html);
      document.body.classList.toggle("has-quote", !!quote());
      changed();
    },
    get() {
      const hidden = document.body.classList.contains("hide-quote");
      document.body.classList.remove("hide-quote"); // 折叠的引用也要算进纯文字版本
      const text = area.innerText.replace(/\u00a0/g, " ").replace(/\n{3,}/g, "\n\n").trim();
      if (hidden) document.body.classList.add("hide-quote");
      return { html: sanitize(area.innerHTML), text };
    },
    prepend,
    setSignature(html) {
      const old = signature();
      if (!html) { old?.remove(); return changed(); }
      const box = document.createElement("div");
      box.className = "signature";
      box.innerHTML = sanitize(html);
      if (old) old.replaceWith(box);
      else if (quote()) quote().before(box);
      else area.append(box);
      changed();
    },
    hideQuote(on) { document.body.classList.toggle("hide-quote", on); },
    run(command, value) {
      area.focus();
      document.execCommand(command, false, value ?? null);
      changed();
      state();
    },
    insertImage(src) {
      area.focus();
      document.execCommand("insertImage", false, src);
      changed();
    },
    focusStart() {
      const p = area.firstElementChild ?? area;
      const range = document.createRange();
      range.setStart(p, 0);
      range.collapse(true);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      area.focus();
    },
  };

  area.addEventListener("input", changed);
  area.addEventListener("focus", () => post({ type: "focus", on: true }));
  area.addEventListener("blur", () => post({ type: "focus", on: false }));
  document.addEventListener("selectionchange", state);
  // 粘贴：保留格式，但先过滤
  area.addEventListener("paste", (e) => {
    const html = e.clipboardData?.getData("text/html");
    const text = e.clipboardData?.getData("text/plain");
    if (!html && !text) return;
    e.preventDefault();
    if (html) document.execCommand("insertHTML", false, sanitize(html));
    else document.execCommand("insertText", false, text);
  });
  area.addEventListener("click", (e) => { if (e.target.closest("a")) e.preventDefault(); });
  post({ type: "ready" });
})();

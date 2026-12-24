// 空状态插画：与 logo 同风格的渐变线条，圆形底 + 图标 + 点缀
import { ICON_PATHS } from "./icons.js";

const GRAD = `<defs><linearGradient id="artg" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#0a56d6"/><stop offset=".5" stop-color="#0a78ff"/><stop offset="1" stop-color="#56b6ff"/></linearGradient></defs>`;
const SPARKS = `<path d="M122 20c1 5 4 8 9 9-5 1-8 4-9 9-1-5-4-8-9-9 5-1 8-4 9-9Z" fill="#7fe3ff"/><circle cx="36" cy="32" r="3" fill="#9db4ff"/><circle cx="132" cy="88" r="2.5" fill="#0a56d6" opacity=".5"/>`;

export function emptyArt(glyph) {
  return `<svg class="zero-art" viewBox="0 0 160 120" aria-hidden="true">${GRAD}
    <circle cx="80" cy="62" r="46" fill="url(#artg)" opacity=".09"/>
    <circle cx="80" cy="62" r="31" style="fill:var(--panel)" stroke="url(#artg)" stroke-opacity=".28" stroke-width="1.5"/>
    <g transform="translate(62 44) scale(1.5)" fill="none" stroke="url(#artg)" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">${ICON_PATHS[glyph] ?? ICON_PATHS.inbox}</g>
    ${SPARKS}</svg>`;
}

// 收件箱清空：Mailcabin 的标志
export const inboxZero = `<svg class="zero-art" viewBox="0 0 160 120" aria-hidden="true">${GRAD}
<circle cx="80" cy="62" r="46" fill="url(#artg)" opacity=".1"/><g transform="translate(35 17) scale(.088)"><path d="M652.0,202.0 A26 26 0 0 1 678.0,176.0 L722.0,176.0 A26 26 0 0 1 748.0,202.0 L748.0,394.0 A26 26 0 0 1 722.0,420.0 L678.0,420.0 A26 26 0 0 1 652.0,394.0 Z" fill="#0A56D6"/><path d="M476.0,186.5 A58 58 0 0 1 548.0,186.5 L836.0,414.6 A58 58 0 0 1 858.0,460.1 L858.0,748.0 A84 84 0 0 1 774.0,832.0 L250.0,832.0 A84 84 0 0 1 166.0,748.0 L166.0,460.1 A58 58 0 0 1 188.0,414.6 Z" fill="#0A56D6"/><path d="M278.0,396.0 A44 44 0 0 1 322.0,352.0 L702.0,352.0 A44 44 0 0 1 746.0,396.0 L746.0,736.0 A44 44 0 0 1 702.0,780.0 L322.0,780.0 A44 44 0 0 1 278.0,736.0 Z" fill="#FFFFFF"/><rect x="352" y="436" width="320" height="34" rx="17" fill="#C6DAF6"/><rect x="352" y="508" width="200" height="34" rx="17" fill="#C6DAF6"/><defs><linearGradient id="zp" x1="0" y1="432" x2="0" y2="832" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#56B6FF"/><stop offset="1" stop-color="#0A78FF"/></linearGradient></defs><path d="M166.0,518.3 A34 34 0 0 1 219.2,490.3 L481.6,669.2 A54 54 0 0 0 542.4,669.2 L804.8,490.3 A34 34 0 0 1 858.0,518.3 L858.0,748.0 A84 84 0 0 1 774.0,832.0 L250.0,832.0 A84 84 0 0 1 166.0,748.0 Z" fill="url(#zp)"/></g>${SPARKS}</svg>`;

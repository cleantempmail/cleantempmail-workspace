#!/usr/bin/env node
// 用 App Store Connect API 查审核状态、提交审核，不用登录网页：
//   npm run ios:status                    各版本的状态、最近的构建
//   npm run ios:submit                    只检查：列出会提交什么，不改任何东西
//   npm run ios:submit -- --yes           建版本、选构建、填更新说明，然后提交审核（通过后自动发布）
//   npm run ios:submit -- --build 202612251214   指定构建，默认用这个版本最新的
// 版本号取自 project.yml，更新说明取自 store/listing.json 的 whatsNew；介绍、截图、审核信息沿用上一版。
// 需要 ios/secrets/appstore.json（keyId、issuerId）和同一文件夹里的 AuthKey_<keyId>.p8，都不提交到 git。
// 密钥在 App Store Connect → 用户和访问 → 集成 里生成和撤销，权限 App Manager 就够
import { sign } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";

const APP = "6851391861";
const ios = resolve(import.meta.dirname, "..");
const [command, ...args] = process.argv.slice(2);
const yes = args.includes("--yes");
const wantedBuild = args.includes("--build") ? args[args.indexOf("--build") + 1] : null;
const fail = (m) => {
  console.error(`✘ ${m}`);
  process.exit(1);
};

const config = join(ios, "secrets/appstore.json");
if (!existsSync(config)) fail("没有找到 ios/secrets/appstore.json，见这个脚本开头的说明");
const { keyId, issuerId } = JSON.parse(readFileSync(config, "utf8"));
const key = readFileSync(join(ios, `secrets/AuthKey_${keyId}.p8`), "utf8");

// 每个令牌最长 20 分钟，这里只给 10 分钟
function token() {
  const b64 = (x) => Buffer.from(typeof x === "string" ? x : JSON.stringify(x)).toString("base64url");
  const t = Math.floor(Date.now() / 1000);
  const body = `${b64({ alg: "ES256", kid: keyId, typ: "JWT" })}.${b64({ iss: issuerId, iat: t, exp: t + 600, aud: "appstoreconnect-v1" })}`;
  return `${body}.${sign("sha256", Buffer.from(body), { key, dsaEncoding: "ieee-p1363" }).toString("base64url")}`;
}

async function api(method, path, data) {
  const res = await fetch(`https://api.appstoreconnect.apple.com/v1/${path}`, {
    method,
    headers: { Authorization: `Bearer ${token()}`, ...(data ? { "Content-Type": "application/json" } : {}) },
    body: data ? JSON.stringify({ data }) : undefined,
  });
  if (res.status === 204) return null;
  const json = await res.json().catch(() => ({}));
  if (!res.ok) fail(`${method} ${path.split("?")[0]} → ${res.status}\n${(json.errors ?? []).map((e) => `  ${e.title}：${e.detail}`).join("\n")}`);
  return json;
}

const STATES = {
  PREPARE_FOR_SUBMISSION: "准备提交", READY_FOR_REVIEW: "已加入待提交", WAITING_FOR_REVIEW: "等待审核", IN_REVIEW: "审核中", ACCEPTED: "已通过",
  PENDING_DEVELOPER_RELEASE: "已通过，等你发布", PENDING_APPLE_RELEASE: "已通过，等苹果发布", PROCESSING_FOR_DISTRIBUTION: "正在上架", READY_FOR_DISTRIBUTION: "已上架",
  REPLACED_WITH_NEW_VERSION: "已被新版取代", REJECTED: "被拒", METADATA_REJECTED: "资料被拒", INVALID_BINARY: "构建无效", DEVELOPER_REJECTED: "自己撤回",
};
const EDITABLE = ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"];

async function versions() {
  const r = await api("GET", `apps/${APP}/appStoreVersions?limit=10&include=build&fields[appStoreVersions]=versionString,appVersionState,releaseType,createdDate,build&fields[builds]=version`);
  const builds = Object.fromEntries((r.included ?? []).map((b) => [b.id, b.attributes.version]));
  return r.data.map((v) => ({ id: v.id, version: v.attributes.versionString, state: v.attributes.appVersionState, release: v.attributes.releaseType, build: builds[v.relationships?.build?.data?.id] }));
}

async function builds(version) {
  const r = await api("GET", `builds?filter[app]=${APP}${version ? `&filter[preReleaseVersion.version]=${version}` : ""}&sort=-uploadedDate&limit=5&fields[builds]=version,processingState,expired,uploadedDate`);
  return r.data.map((b) => ({ id: b.id, ...b.attributes }));
}

if (command === "status") {
  for (const v of await versions()) console.log(`${v.version}  ${STATES[v.state] ?? v.state}${v.build ? `  构建 ${v.build}` : ""}`);
  console.log("\n最近上传的构建：");
  for (const b of await builds()) console.log(`  ${b.version}  ${b.processingState === "VALID" ? "可以使用" : b.processingState}${b.expired ? "（已过期）" : ""}  ${b.uploadedDate}`);
} else if (command === "submit") {
  const version = readFileSync(join(ios, "project.yml"), "utf8").match(/MARKETING_VERSION: "([\d.]+)"/)[1];
  const listing = JSON.parse(readFileSync(join(ios, "store/listing.json"), "utf8"));
  const all = await versions();
  let current = all.find((v) => v.version === version);
  if (current && !EDITABLE.includes(current.state)) fail(`${version} 现在是「${STATES[current.state] ?? current.state}」，不能再提交`);
  const usable = (await builds(version)).filter((b) => b.processingState === "VALID" && !b.expired);
  const build = wantedBuild ? usable.find((b) => b.version === wantedBuild) : usable[0];
  if (!build) fail(`${version} 没有可以使用的构建${wantedBuild ? ` ${wantedBuild}` : ""}：先运行 npm run ios:testflight，并等苹果处理完`);

  console.log(`版本 ${version}（${current ? "已有草稿" : "新建"}），构建 ${build.version}，审核通过后自动发布\n`);
  for (const [locale, l] of Object.entries(listing)) {
    if (locale === "shared") continue;
    if (!l.whatsNew) fail(`store/listing.json 的 ${locale} 里没有 whatsNew`);
    console.log(`${locale}\n${l.whatsNew}\n`);
  }
  if (!yes) {
    console.log("以上只是检查，什么都没有改。确认后加 --yes 提交。");
    process.exit(0);
  }

  const attached = { build: { data: { type: "builds", id: build.id } } };
  if (current) await api("PATCH", `appStoreVersions/${current.id}`, { type: "appStoreVersions", id: current.id, attributes: { releaseType: "AFTER_APPROVAL" }, relationships: attached });
  else {
    const made = await api("POST", "appStoreVersions", {
      type: "appStoreVersions", attributes: { platform: "IOS", versionString: version, releaseType: "AFTER_APPROVAL" },
      relationships: { app: { data: { type: "apps", id: APP } }, ...attached },
    });
    current = { id: made.data.id };
  }
  const pages = (await api("GET", `appStoreVersions/${current.id}/appStoreVersionLocalizations?fields[appStoreVersionLocalizations]=locale`)).data;
  for (const p of pages) {
    const text = listing[p.attributes.locale]?.whatsNew;
    if (!text) fail(`商店里有 ${p.attributes.locale}，但 listing.json 里没有它的更新说明`);
    await api("PATCH", `appStoreVersionLocalizations/${p.id}`, { type: "appStoreVersionLocalizations", id: p.id, attributes: { whatsNew: text } });
  }
  const review = await api("GET", `appStoreVersions/${current.id}/appStoreReviewDetail?fields[appStoreReviewDetails]=demoAccountName,demoAccountRequired,notes`);
  if (!review?.data?.attributes.demoAccountName || !review.data.attributes.notes) fail("审核用的测试邮箱或备注是空的，请先在 App Store Connect 网页上补好");

  // 上次建了但没提交的清单接着用
  const open = (await api("GET", `reviewSubmissions?filter[app]=${APP}&filter[platform]=IOS&filter[state]=READY_FOR_REVIEW&include=items&limit=1`)).data[0];
  const submission = open ?? (await api("POST", "reviewSubmissions", { type: "reviewSubmissions", attributes: { platform: "IOS" }, relationships: { app: { data: { type: "apps", id: APP } } } })).data;
  if (!open?.relationships?.items?.data?.length) {
    await api("POST", "reviewSubmissionItems", {
      type: "reviewSubmissionItems",
      relationships: { reviewSubmission: { data: { type: "reviewSubmissions", id: submission.id } }, appStoreVersion: { data: { type: "appStoreVersions", id: current.id } } },
    });
  }
  await api("PATCH", `reviewSubmissions/${submission.id}`, { type: "reviewSubmissions", id: submission.id, attributes: { submitted: true } });
  const after = (await versions()).find((v) => v.version === version);
  console.log(`✔ 已提交：${version}（构建 ${after?.build}）现在是「${STATES[after?.state] ?? after?.state}」`);
} else fail("用法：appstore.mjs status | submit [--yes] [--build 构建号]");

/// 向 Cloudflare 申请的权限，对应部署和配置用到的每一类接口。
/// 创建授权应用（OAuth client）时要勾选同样的一组，见 ios/README.md
public enum CloudflareScopes {
    public static let all = [
        "offline_access", // 过期后自动换新，不用反复授权
        "user-details.read", // 认出是谁
        "account-settings.read", // 列出账户
        "workers-scripts.admin", // 新建和更新邮箱服务（2026-09 起新建要 Admin，旧的 workers-scripts.write 不够）
        "workers-routes.write", // 给邮箱配自己域名下的网址
        "d1.write", // 数据库
        "workers-kv-storage.write", // 免绑卡存储里的大附件
        "workers-r2.write", // 开通了 R2 时存邮件原文
        "zone.read", // 列出域名
        "zone-settings.write", // 开启收信
        "dns.write", // 收信和发信需要的域名记录
        "email-routing-rule.write", // 把所有地址的邮件交给邮箱服务
        "email-sending.write", // 付费账户直接用 Cloudflare 发信
    ]
}

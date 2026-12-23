import MailcabinCore
import SwiftUI

/// 发件人头像：通过验证的品牌显示图标，其他显示名字首字
struct AvatarView: View {
    let person: MailAddress
    var verified = false
    var size: CGFloat = 42
    @Environment(AppModel.self) private var app
    @State private var brand: UIImage?

    var body: some View {
        ZStack {
            if let brand {
                Circle().fill(.white)
                Image(uiImage: brand).resizable().scaledToFit().frame(width: size * 0.62, height: size * 0.62)
                Circle().stroke(.quaternary, lineWidth: 1)
            } else {
                Circle().fill(LinearGradient(colors: [Color(red: 0.65, green: 0.68, blue: 0.74), Color(red: 0.51, green: 0.53, blue: 0.59)], startPoint: .top, endPoint: .bottom))
                Text(initial).font(.system(size: size * 0.44, weight: .medium, design: .rounded)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .task(id: verified ? person.address : "") {
            brand = verified ? await AvatarLoader.shared.image(for: person.address, app: app) : nil
        }
    }

    private var initial: String {
        let source = person.name.isEmpty ? person.address : person.name
        return source.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "?"
    }

}

/// 品牌图标由用户自己的邮箱服务代取，手机不直接访问第三方。同一个域名只取一次
@MainActor
final class AvatarLoader {
    static let shared = AvatarLoader()
    private var images: [String: UIImage?] = [:]
    private var tasks: [String: Task<UIImage?, Never>] = [:]

    func image(for address: String, app: AppModel) async -> UIImage? {
        guard let domain = address.split(separator: "@").last.map({ $0.lowercased() }) else { return nil }
        if let known = images[domain] { return known }
        if let task = tasks[domain] { return await task.value }
        let task = Task { () -> UIImage? in
            if let saved = await app.cache.data(.avatar, domain) { return UIImage(data: saved) }
            guard let data = try? await app.call({ try await $0.avatar(domain: domain) }), let image = UIImage(data: data) else { return nil }
            await app.cache.save(data: data, .avatar, domain)
            return image
        }
        tasks[domain] = task
        let image = await task.value
        images[domain] = image
        tasks[domain] = nil
        return image
    }

    func reset() { images = [:] }
}

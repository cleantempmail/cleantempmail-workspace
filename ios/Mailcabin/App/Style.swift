import SwiftUI

/// 界面的共同样式：尽量用系统自带的颜色和控件，iOS 26 起用系统的玻璃效果，更早的系统用磨砂材质
extension View {
    @ViewBuilder
    func floating(in shape: some InsettableShape = Capsule()) -> some View {
        if #available(iOS 26, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.quaternary, lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.1), radius: 10, y: 3)
        }
    }

    /// 灰底上的白色卡片，和系统「设置」「邮件」一样
    func card(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 22, style: .continuous))
    }

    /// 标题下面的小字（iOS 26 起才有）
    @ViewBuilder
    func subtitle(_ text: String) -> some View {
        if #available(iOS 26, *) { navigationSubtitle(text) } else { self }
    }

    /// 页面上最主要的按钮
    @ViewBuilder
    func prominentButton() -> some View {
        if #available(iOS 26, *) { buttonStyle(.glassProminent) } else { buttonStyle(.borderedProminent) }
    }
}

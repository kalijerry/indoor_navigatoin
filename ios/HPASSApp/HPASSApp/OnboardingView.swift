import SwiftUI

/// 第一次打开（顾客模式）的欢迎页：一屏说清楚能做什么、隐私怎么保护，点「继续」后才开始定位、弹系统权限框。
/// 见 docs/uiux-v2.md 第 2 节第 3 步。
struct OnboardingView: View {
    var onContinue: () -> Void
    @State private var showPrivacy = false

    private struct Feature: Identifiable {
        let symbol: String
        let title: String
        let text: String
        var id: String { title }
    }

    private let features = [
        Feature(symbol: "location.fill", title: "打开就知道你在哪", text: "拿着手机走几步自动定位，不用扫码，也不用点起点。"),
        Feature(symbol: "figure.walk", title: "一步一步带你去", text: "搜索目的地，跟着路线和转向提示走。"),
        Feature(symbol: "hand.raised.fill", title: "只在你的手机上计算", text: "默认不开摄像头，你的位置不会上传给别人。"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.xxl) {
                    Image(systemName: "location.north.fill")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 96, height: 96)
                        .background(
                            LinearGradient(colors: [Color(red: 0.24, green: 0.61, blue: 1), Color(red: 0, green: 0.38, blue: 0.87)],
                                           startPoint: .top, endPoint: .bottom),
                            in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .shadow(color: .blue.opacity(0.3), radius: 16, x: 0, y: 8)
                        .padding(.top, 72)
                        .accessibilityHidden(true)
                    Text("在室内，\n也能找到路")
                        .font(.largeTitle.weight(.bold))
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                        ForEach(features) { f in
                            HStack(alignment: .top, spacing: DS.Spacing.l) {
                                Image(systemName: f.symbol)
                                    .font(.title2)
                                    .foregroundStyle(DS.Palette.accent)
                                    .frame(width: 36)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.title).font(.headline)
                                    Text(f.text).font(.subheadline).foregroundStyle(DS.Palette.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.horizontal, DS.Spacing.xl)
                }
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            VStack(spacing: DS.Spacing.m) {
                VStack(spacing: 2) {
                    Text("接下来会请你允许使用「运动与健身」，用来识别你的步伐。")
                        .font(.footnote).foregroundStyle(DS.Palette.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("了解我们如何保护你的数据…") { showPrivacy = true }
                        .font(.footnote)
                }
                Button {
                    Haptics.tap()
                    onContinue()
                } label: { Text("继续") }
                .buttonStyle(.dsPrimary)
            }
            .padding(.horizontal, DS.Spacing.xl)
            .padding(.bottom, DS.Spacing.l)
            .frame(maxWidth: 520)
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .sheet(isPresented: $showPrivacy) {
            NavigationStack {
                ScrollView {
                    PermissionExplainer(items: PermissionExplainer.positioning).padding(DS.Spacing.l)
                }
                .navigationTitle("隐私与权限")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("好") { showPrivacy = false } } }
            }
            .presentationDetents([.medium, .large])
        }
    }
}

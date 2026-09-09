import SwiftUI

struct JobView: View {
    @ObservedObject var model: JobModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                if model.state == .running {
                    QuietIconButton(symbol: "xmark", label: "Cancel conversion") { model.cancel?() }
                } else if model.state == .saving {
                    ProgressView().controlSize(.small).frame(width: 26, height: 26)
                } else {
                    Image(systemName: model.state == .complete ? "checkmark.circle.fill" : (model.state == .failed ? "exclamationmark.circle" : "info.circle"))
                        .foregroundStyle(model.state == .complete ? HoneycrispStyle.orange : Color.secondary)
                        .font(.system(size: 19))
                }
                Text(model.title).font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                    .overlay { WindowDragRegion().accessibilityHidden(true) }
                if !model.isWorking { QuietIconButton(symbol: "xmark", label: "Dismiss") { model.dismiss?() } }
            }
            Text(model.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(model.state == .failed || model.state == .needsSave ? 7 : 2).fixedSize(horizontal: false, vertical: true)
            if model.state == .running {
                ProgressView(value: model.progress).progressViewStyle(.linear).tint(HoneycrispStyle.orange).controlSize(.small)
                    .accessibilityLabel("Conversion progress")
            } else if model.state == .needsSave {
                HStack {
                    Spacer()
                    Button("Save files…") { model.show?() }.controlSize(.small)
                }
            }
        }
        .padding(16).frame(width: 345)
        .background { Backdrop(material: .popover, cornerRadius: 21) }
        .clipShape(RoundedRectangle(cornerRadius: 21))
        .overlay(RoundedRectangle(cornerRadius: 21).strokeBorder(.white.opacity(0.2), lineWidth: 0.7))
    }
}

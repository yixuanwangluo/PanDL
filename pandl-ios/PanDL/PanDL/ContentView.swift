import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var vm = DownloadViewModel()

    var body: some View {
        NavigationStack {
            List {
                linkSection
                if vm.needsPasscode {
                    passcodeSection
                }
                statusSection
                filesSection
            }
            .navigationTitle("网盘下载")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        vm.showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $vm.showSettings) {
                SettingsView(vm: vm)
            }
        }
    }

    // MARK: sections

    private var linkSection: some View {
        Section {
            HStack {
                TextField("粘贴分享链接", text: $vm.shareLink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("粘贴") {
                    vm.pasteFromClipboard()
                }
            }
            Button {
                vm.parse()
            } label: {
                HStack {
                    Spacer()
                    if vm.isParsing {
                        ProgressView()
                    }
                    Text(vm.isParsing ? "解析中…" : "解析")
                    Spacer()
                }
            }
            .disabled(vm.isParsing || vm.shareLink.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("分享链接")
        } footer: {
            Text("支持夸克、UC、蓝奏、小飞机、光鸭分享链接。粘贴整段文字也可以，会自动提取其中的链接。")
        }
    }

    private var passcodeSection: some View {
        Section {
            HStack {
                TextField("提取码", text: $vm.passcode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("重新解析") {
                    vm.parse()
                }
            }
        } header: {
            Text("提取码")
        } footer: {
            Text("这个分享需要提取码，输入后点重新解析。")
        }
    }

    private var statusSection: some View {
        Section {
            HStack {
                Text(vm.statusMessage.isEmpty ? "粘贴链接后点“解析”" : vm.statusMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if !vm.files.isEmpty {
                    Button(vm.isDownloadingAll ? "下载中…" : "全部下载") {
                        vm.downloadAll()
                    }
                    .disabled(vm.isDownloadingAll)
                }
            }
        }
    }

    private var filesSection: some View {
        Section {
            if vm.files.isEmpty {
                Text("暂无文件")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(vm.files) { file in
                    FileRowView(file: file, state: vm.state(for: file),
                                onDownload: { vm.download(file) },
                                onCancel: { vm.cancelDownload(file) },
                                onOpenFolder: { vm.openFolder(file) })
                }
            }
        } header: {
            Text("文件列表")
        } footer: {
            Text("文件保存在 App 的“文稿”文件夹，可在“文件”App 里查看。重名文件会自动保存为“名字 (1).ext”。")
        }
    }
}

// MARK: - File row

struct FileRowView: View {
    let file: ShareFile
    let state: DownloadState
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onOpenFolder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(file.name)
                    .font(.body)
                    .lineLimit(2)
                Spacer()
                Text(file.platform.displayName)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
            }
            HStack {
                Text(file.sizeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                actionButton
            }
            if state.isDownloading {
                ProgressView(value: state.progress)
            }
            if case .downloading = state {
                Text(state.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if case .done = state {
                Text(state.statusText)
                    .font(.caption)
                    .foregroundStyle(.green)
            } else if case .failed = state {
                Text(state.statusText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var actionButton: some View {
        if file.isDir {
            Button("打开") { onOpenFolder() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        } else if state.isDownloading {
            Button("取消") { onCancel() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        } else if case .done = state {
            Text("已完成")
                .font(.caption)
                .foregroundStyle(.green)
        } else {
            Button("下载") { onDownload() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var vm: DownloadViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $vm.threads, in: 0...32) {
                        HStack {
                            Text("下载线程")
                            Spacer()
                            Text(vm.threads == 0 ? "自动" : "\(vm.threads)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Picker("分片大小", selection: $vm.chunkSizeKB) {
                        Text("64 KB").tag(64)
                        Text("128 KB").tag(128)
                        Text("256 KB").tag(256)
                        Text("1 MB").tag(1024)
                    }
                } header: {
                    Text("下载设置")
                } footer: {
                    Text("0 = 自动（夸克 8 / UC 16 / 蓝奏 8 / 小飞机 8 / 光鸭 8）；线程太多反而会被服务端限速，建议 8～16。")
                }

                Section {
                    Text(vm.documentsPathText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("在“文件”App 中查看") {
                        openDocumentsInFiles()
                    }
                } header: {
                    Text("保存位置")
                } footer: {
                    Text("文件保存在 App 的“文稿”文件夹，打开系统“文件”App → 浏览 → 我的 iPhone → 网盘下载即可看到。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func openDocumentsInFiles() {
        // 打开系统“文件”App（shareddocuments  scheme）
        if let url = URL(string: "shareddocuments:///"),
           UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        }
    }
}

#Preview {
    ContentView()
}

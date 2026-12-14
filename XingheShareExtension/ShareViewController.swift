import UIKit
import UniformTypeIdentifiers

private enum LoadedShare {
    case url(URL, title: String?)
    case text(String, title: String?)
    case file(LoadedFile, title: String?)
}

private struct LoadedFile: @unchecked Sendable {
    let provider: NSItemProvider
    let typeIdentifier: String
    let suggestedName: String?
    let mime: String?
}

private struct StoredFileResult {
    let filename: String
    let mime: String
    let size: Int?
    let inlineStored: Bool
    let note: String
}

private func makeStoredFileResult(
    _ stored: ContinuityStoredFile,
    originalMime: String?
) -> StoredFileResult {
    let mime: String
    if let originalMime, !originalMime.isEmpty {
        mime = originalMime
    } else {
        mime = stored.mime
    }
    return StoredFileResult(
        filename: stored.filename,
        mime: mime,
        size: stored.size,
        inlineStored: true,
        note: "正文已保存到 App Group，可由局域网接口取回。"
    )
}

private func makeMetadataOnlyFileResult(
    filename: String,
    mime: String?,
    size: Int?,
    fallbackExtension: String?
) -> StoredFileResult {
    let name = ContinuityFileStore.sanitizedFilename(
        filename,
        fallbackExtension: fallbackExtension
    )
    let resolvedMime: String
    if let mime, !mime.isEmpty {
        resolvedMime = mime
    } else {
        resolvedMime = ContinuityFileStore.mime(for: name)
    }
    let note: String
    if !ContinuityShared.hasAppGroup {
        note = "App Group 不可用：仅发送文件元数据，正文请走 FileBridge。"
    } else if let size, size > ContinuityFileStore.maxInlineBytes {
        note = "文件超过 8 MB：仅发送元数据，正文请走 FileBridge。"
    } else {
        note = "文件正文未保存：仅发送元数据，正文请走 FileBridge。"
    }
    return StoredFileResult(
        filename: name,
        mime: resolvedMime,
        size: size,
        inlineStored: false,
        note: note
    )
}

/// System share sheet entry point.
///
/// Collects URL/text/file into SharedItem, stores the envelope before any
/// network call, then posts `{record,item}` to the relay. A failed/offline send
/// stays queued and is reported as queued, never as success.
@MainActor
final class ShareViewController: UIViewController {
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let primaryButton = UIButton(type: .system)
    private let secondaryButton = UIButton(type: .system)

    private let configStack = UIStackView()
    private let relayField = UITextField()
    private let tokenField = UITextField()
    private let deviceField = UITextField()
    private let targetField = UITextField()

    private var didStart = false
    private var link: ContinuityLink?
    private var shareTitle: String?
    private var item: SharedItem?
    private var envelope: ContinuityEnvelope?
    private var extraNote: String?
    private var autoDismissWorkItem: DispatchWorkItem?

    override func viewDidLoad() {
        super.viewDidLoad()
        configureUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart else { return }
        didStart = true
        Task { await start() }
    }

    // MARK: - UI

    private func configureUI() {
        view.backgroundColor = .systemBackground
        preferredContentSize = CGSize(width: 0, height: 380)

        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        titleLabel.text = "发送到华为"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center

        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 5
        detailLabel.textAlignment = .center
        detailLabel.lineBreakMode = .byTruncatingTail

        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.numberOfLines = 5
        statusLabel.textAlignment = .center
        statusLabel.textColor = .secondaryLabel
        statusLabel.text = "准备中…"

        spinner.hidesWhenStopped = true

        primaryButton.setTitle("重试", for: .normal)
        primaryButton.addTarget(
            self,
            action: #selector(primaryAction),
            for: .touchUpInside
        )
        primaryButton.isHidden = true

        secondaryButton.setTitle("取消", for: .normal)
        secondaryButton.addTarget(
            self,
            action: #selector(finish),
            for: .touchUpInside
        )

        configStack.axis = .vertical
        configStack.spacing = 8
        configStack.isHidden = true

        let fields = [relayField, tokenField, deviceField, targetField]
        for field in fields {
            field.borderStyle = .roundedRect
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.font = .preferredFont(forTextStyle: .footnote)
            configStack.addArrangedSubview(field)
        }
        relayField.placeholder = "relay 地址 http://192.168.1.100:8788"
        tokenField.placeholder = "relay Token"
        tokenField.isSecureTextEntry = true
        deviceField.placeholder = "本机 deviceId（iphone-demo）"
        targetField.placeholder = "目标 deviceId（huawei-demo）"

        let saveButton = UIButton(type: .system)
        saveButton.setTitle("保存配置并重试", for: .normal)
        saveButton.addTarget(
            self,
            action: #selector(saveConfigAndRetry),
            for: .touchUpInside
        )
        configStack.addArrangedSubview(saveButton)

        let buttons = UIStackView(arrangedSubviews: [secondaryButton, primaryButton])
        buttons.axis = .horizontal
        buttons.distribution = .fillEqually
        buttons.spacing = 12

        let spinnerRow = UIStackView(arrangedSubviews: [spinner])
        spinnerRow.axis = .horizontal
        spinnerRow.alignment = .center

        let stack = UIStackView(arrangedSubviews: [
            titleLabel,
            detailLabel,
            spinnerRow,
            statusLabel,
            configStack,
            buttons,
        ])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 16
            ),
            card.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -16
            ),
            card.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor,
                constant: 16
            ),
            card.bottomAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -16
            ),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
    }

    // MARK: - Flow

    private func start() async {
        // 分享到“发送到华为”本身就是接续意图。置位后，下一次 BLE
        // 心跳会唤醒主 App 并拉起 18081，不需要用户先去控制中心手动开启。
        guard let payload = await loadPayload() else {
            showTerminalError("没有读到可分享的网页、文本或文件。")
            return
        }
        switch payload {
        case .url(let url, let title):
            await handleURL(url, title: title)
        case .text(let text, let title):
            let otp = ContinuityText.looksLikeOTP(text)
            if !otp, let link = ContinuityLinkParser.parse(text) {
                await handleLink(link, title: title)
            } else {
                await handleText(text, title: title, isOTP: otp)
            }
        case .file(let file, let title):
            await handleFile(file, title: title)
        }
    }

    private func handleURL(_ url: URL, title: String?) async {
        guard let link = ContinuityLinkParser.parse(url.absoluteString) else {
            showTerminalError("不支持的 URL：只支持 http(s)、b23 或 B 站链接。")
            return
        }
        await handleLink(link, title: title)
    }

    private func handleLink(_ initial: ContinuityLink, title: String?) async {
        var parsed = initial
        detailLabel.text = parsed.canonicalUrl

        if parsed.needsShortLinkResolution {
            setStatus("正在解析 b23 短链…", color: .secondaryLabel)
            parsed = await ContinuityLinkResolver.resolveShortLink(parsed)
            detailLabel.text = parsed.canonicalUrl
        }

        var resolvedTitle = title
        if resolvedTitle == nil,
           parsed.kind == .bilibiliVideo,
           let url = URL(string: parsed.canonicalUrl) {
            setStatus("正在读取公开页面标题…", color: .secondaryLabel)
            resolvedTitle = await ContinuityTitleScraper.fetchPublicOpenGraphTitle(
                for: url
            )
        }

        let id = UUID().uuidString
        let createdAt = ContinuityRecordFactory.milliseconds()
        let item = SharedItemFactory.url(
            id: id,
            canonicalUrl: parsed.canonicalUrl,
            title: resolvedTitle,
            sourceApp: parsed.app == .bilibili ? "bilibili" : "browser",
            createdAt: createdAt
        )
        let config = ContinuityConfig.load()
        let record = ContinuityRecordFactory.make(
            link: parsed,
            title: resolvedTitle,
            sourceDeviceId: config.sourceDeviceId,
            targetDeviceId: config.targetDeviceId,
            id: id,
            createdAt: createdAt
        )
        let envelope = ContinuityEnvelope(record: record, item: item)

        self.link = parsed
        self.shareTitle = resolvedTitle
        self.item = item
        self.envelope = envelope
        self.extraNote = nil
        _ = ContinuityStore.shared.add(envelope)
        detailLabel.text = "\(record.title)\n\(record.canonicalUrl)"
        await send(envelope)
    }

    private func handleText(
        _ raw: String,
        title: String?,
        isOTP: Bool
    ) async {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            showTerminalError("分享的文本为空。")
            return
        }

        let id = UUID().uuidString
        let createdAt = ContinuityRecordFactory.milliseconds()
        let item = SharedItemFactory.text(
            id: id,
            text: text,
            title: title,
            createdAt: createdAt
        )
        let config = ContinuityConfig.load()
        let record = ContinuityRecordFactory.make(
            item: item,
            title: title,
            sourceDeviceId: config.sourceDeviceId,
            targetDeviceId: config.targetDeviceId
        )
        let envelope = ContinuityEnvelope(record: record, item: item)

        self.link = nil
        self.shareTitle = title
        self.item = item
        self.envelope = envelope
        self.extraNote = isOTP
            ? "验证码文本只会写入剪贴板，不会自动填入。"
            : nil
        _ = ContinuityStore.shared.add(envelope)
        detailLabel.text = isOTP
            ? "验证码文本"
            : ContinuityText.summary(text)
        await send(envelope)
    }

    private func handleFile(
        _ file: LoadedFile,
        title: String?
    ) async {
        let id = UUID().uuidString
        let createdAt = ContinuityRecordFactory.milliseconds()
        setStatus("正在读取文件…", color: .secondaryLabel)
        let stored = await storeFile(file, id: id)

        let item = SharedItemFactory.file(
            id: id,
            filename: stored.filename,
            title: title,
            mime: stored.mime,
            size: stored.size,
            createdAt: createdAt
        )
        let config = ContinuityConfig.load()
        let record = ContinuityRecordFactory.make(
            item: item,
            title: title,
            sourceDeviceId: config.sourceDeviceId,
            targetDeviceId: config.targetDeviceId
        )
        let envelope = ContinuityEnvelope(record: record, item: item)

        self.link = nil
        self.shareTitle = title
        self.item = item
        self.envelope = envelope
        self.extraNote = stored.note
        _ = ContinuityStore.shared.add(envelope)

        var detail = "\(stored.filename)\n\(formattedSize(stored.size))"
        if !stored.inlineStored {
            detail += "\n\(stored.note)"
        }
        detailLabel.text = detail
        await send(envelope)
    }

    private func send(_ envelope: ContinuityEnvelope) async {
        setSending(true)
        let config = ContinuityConfig.load()
        if envelope.item.kind == .file {
            // Ask the host app's BLE heartbeat to bring up iPhone:18081
            // before Huawei receives a ticket that points at that listener.
            ContinuityPendingStart.request()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        var delivered = false
        // 接续主链路只有一个方向：记录写入 App Group，华为后台轮询
        if config.isDirectConfigured {
            do {
                let result = try await ContinuityDelivery.shared.send(
                    envelope,
                    config: config
                )
                ContinuityStore.shared.markRelayed(
                    id: envelope.record.id,
                    eventId: result.eventId
                )
                delivered = true
            } catch {
                // Relay 只是可选后备；失败不影响华为局域网拉取。
                _ = error
            }
        }
        setSending(false)
        statusLabel.textColor = delivered ? .systemGreen : .systemOrange
        var message = "已交给华为，BLELive 会在后台拉取。"
        message = delivered ? "已发送到华为" : "已保存，华为在线时自动发送（已排队）"
        if let extraNote {
            message += "\n\(extraNote)"
        }
        statusLabel.text = message
        primaryButton.isHidden = delivered
        secondaryButton.setTitle("完成", for: .normal)
        if delivered {
            scheduleAutoDismiss(after: 1.2)
        }
    }

    private func setSending(_ sending: Bool) {
        if sending {
            spinner.startAnimating()
            primaryButton.isHidden = true
            secondaryButton.setTitle("取消", for: .normal)
            setStatus("正在发送到华为…", color: .secondaryLabel)
        } else {
            spinner.stopAnimating()
        }
    }

    private func setStatus(_ text: String, color: UIColor) {
        statusLabel.textColor = color
        statusLabel.text = text
    }

    private func showTerminalError(_ message: String) {
        cancelAutoDismiss()
        spinner.stopAnimating()
        statusLabel.textColor = .systemRed
        statusLabel.text = message
        primaryButton.isHidden = true
        secondaryButton.setTitle("完成", for: .normal)
    }

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        cancelAutoDismiss()
        let work = DispatchWorkItem { [weak self] in
            self?.finish()
        }
        autoDismissWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + seconds,
            execute: work
        )
    }

    private func cancelAutoDismiss() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
    }

    private func showConfigFieldsIfNeeded() {
        let config = ContinuityConfig.load()
        guard !config.isConfigured && !config.isDirectConfigured else { return }
        if relayField.text?.isEmpty ?? true {
            relayField.text = config.baseURL
        }
        if tokenField.text?.isEmpty ?? true {
            tokenField.text = config.token
        }
        if deviceField.text?.isEmpty ?? true {
            deviceField.text = config.sourceDeviceId
        }
        if targetField.text?.isEmpty ?? true {
            targetField.text = config.targetDeviceId
        }
        configStack.isHidden = false
        preferredContentSize = CGSize(width: 0, height: 640)
    }

    @objc private func primaryAction() {
        if configStack.isHidden {
            retrySend()
        } else {
            saveConfigAndRetry()
        }
    }

    private func retrySend() {
        guard let envelope = envelope else { return }
        Task { await send(envelope) }
    }

    @objc private func saveConfigAndRetry() {
        let defaults = ContinuityShared.sharedDefaults ?? UserDefaults.standard
        let baseURL = relayField.text?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let token = tokenField.text?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let deviceId = deviceField.text?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetDeviceId = targetField.text?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        defaults.set(baseURL, forKey: ContinuitySettingsKey.relayBaseURL)
        defaults.set(token, forKey: ContinuitySettingsKey.relayToken)
        defaults.set(deviceId, forKey: ContinuitySettingsKey.deviceId)
        defaults.set(targetDeviceId, forKey: ContinuitySettingsKey.targetDeviceId)

        let config = ContinuityConfig.load()
        guard config.isConfigured else {
            statusLabel.textColor = .systemRed
            statusLabel.text = "配置不完整：relay 地址必须是 http(s)，Token 不能为空。"
            return
        }
        guard let item = item else { return }
        if let oldEnvelope = envelope {
            ContinuityStore.shared.removeQueued(id: oldEnvelope.record.id)
        }

        let rebuiltRecord: ContinuityRecord
        if item.kind == .url, let link = link {
            rebuiltRecord = ContinuityRecordFactory.make(
                link: link,
                title: shareTitle,
                sourceDeviceId: config.sourceDeviceId,
                targetDeviceId: config.targetDeviceId,
                id: item.id,
                createdAt: item.createdAt
            )
        } else {
            rebuiltRecord = ContinuityRecordFactory.make(
                item: item,
                title: shareTitle,
                sourceDeviceId: config.sourceDeviceId,
                targetDeviceId: config.targetDeviceId
            )
        }
        let rebuiltEnvelope = ContinuityEnvelope(
            record: rebuiltRecord,
            item: item
        )
        envelope = rebuiltEnvelope
        _ = ContinuityStore.shared.add(rebuiltEnvelope)
        configStack.isHidden = true
        preferredContentSize = CGSize(width: 0, height: 380)
        Task { await send(rebuiltEnvelope) }
    }

    @objc private func finish() {
        cancelAutoDismiss()
        extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
    }

    // MARK: - Share sheet input

    private func loadPayload() async -> LoadedShare? {
        let inputItems = extensionContext?.inputItems ?? []
        let items = inputItems.compactMap { $0 as? NSExtensionItem }
        var urls: [URL] = []
        var texts: [String] = []
        var files: [LoadedFile] = []
        var pageTitle: String?

        for item in items {
            if pageTitle == nil, let attributed = item.attributedTitle?.string {
                let cleaned = attributed.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if !cleaned.isEmpty {
                    pageTitle = cleaned
                }
            }
            if let content = item.attributedContentText?.string {
                let cleaned = content.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if !cleaned.isEmpty {
                    texts.append(cleaned)
                }
            }
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(
                    UTType.fileURL.identifier
                ) {
                    files.append(
                        LoadedFile(
                            provider: provider,
                            typeIdentifier: UTType.fileURL.identifier,
                            suggestedName: provider.suggestedName,
                            mime: nil
                        )
                    )
                    continue
                }
                if provider.hasItemConformingToTypeIdentifier(
                    UTType.url.identifier
                ) {
                    if let value = await loadItem(
                        provider,
                        typeIdentifier: UTType.url.identifier
                    ), let url = urlValue(value) {
                        if url.isFileURL {
                            files.append(
                                LoadedFile(
                                    provider: provider,
                                    typeIdentifier: UTType.url.identifier,
                                    suggestedName: url.lastPathComponent,
                                    mime: nil
                                )
                            )
                        } else {
                            urls.append(url)
                        }
                    }
                    continue
                }
                if provider.hasItemConformingToTypeIdentifier(
                    UTType.plainText.identifier
                ) {
                    if let value = await loadItem(
                        provider,
                        typeIdentifier: UTType.plainText.identifier
                    ), let text = stringValue(value) {
                        texts.append(text)
                    }
                    continue
                }
                if provider.hasItemConformingToTypeIdentifier(
                    UTType.text.identifier
                ) {
                    if let value = await loadItem(
                        provider,
                        typeIdentifier: UTType.text.identifier
                    ), let text = stringValue(value) {
                        texts.append(text)
                    }
                    continue
                }
                if let file = fileProvider(from: provider) {
                    files.append(file)
                }
            }
        }

        if let url = urls.first {
            return .url(url, title: pageTitle)
        }
        if let linkedText = texts.first(
            where: { ContinuityLinkParser.parse($0) != nil }
        ) {
            return .text(linkedText, title: pageTitle)
        }
        if let file = files.first {
            return .file(file, title: pageTitle)
        }
        if let text = texts.first {
            return .text(text, title: pageTitle)
        }
        return nil
    }

    private func fileProvider(from provider: NSItemProvider) -> LoadedFile? {
        for identifier in provider.registeredTypeIdentifiers {
            guard let type = UTType(identifier) else { continue }
            if type.conforms(to: .text) || type.conforms(to: .url) {
                continue
            }
            if type.conforms(to: .item)
                || type.conforms(to: .content)
                || type.conforms(to: .data) {
                return LoadedFile(
                    provider: provider,
                    typeIdentifier: identifier,
                    suggestedName: provider.suggestedName,
                    mime: type.preferredMIMEType
                )
            }
        }
        return nil
    }

    private func storeFile(
        _ file: LoadedFile,
        id: String
    ) async -> StoredFileResult {
        let fallbackExtension = UTType(file.typeIdentifier)?
            .preferredFilenameExtension
        let fallbackName = file.suggestedName ?? "shared-file"

        if let representation = await copyFileRepresentation(
            file,
            id: id,
            fallbackExtension: fallbackExtension
        ) {
            return representation
        }

        if let value = await loadItem(
            file.provider,
            typeIdentifier: file.typeIdentifier
        ) {
            if let url = urlValue(value) {
                let name = file.suggestedName ?? url.lastPathComponent
                if let stored = ContinuityFileStore.store(
                    fileAt: url,
                    id: id,
                    filename: name
                ) {
                    return makeStoredFileResult(
                        stored,
                        originalMime: file.mime
                    )
                }
                return makeMetadataOnlyFileResult(
                    filename: name,
                    mime: file.mime,
                    size: fileSize(url),
                    fallbackExtension: url.pathExtension.isEmpty
                        ? fallbackExtension
                        : url.pathExtension
                )
            }
            if let data = value as? Data {
                if let stored = ContinuityFileStore.store(
                    data: data,
                    id: id,
                    filename: fallbackName
                ) {
                    return makeStoredFileResult(
                        stored,
                        originalMime: file.mime
                    )
                }
                return makeMetadataOnlyFileResult(
                    filename: fallbackName,
                    mime: file.mime,
                    size: data.count,
                    fallbackExtension: fallbackExtension
                )
            }
        }

        return makeMetadataOnlyFileResult(
            filename: fallbackName,
            mime: file.mime,
            size: nil,
            fallbackExtension: fallbackExtension
        )
    }

    private func copyFileRepresentation(
        _ file: LoadedFile,
        id: String,
        fallbackExtension: String?
    ) async -> StoredFileResult? {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<StoredFileResult?, Never>) in
            file.provider.loadFileRepresentation(
                forTypeIdentifier: file.typeIdentifier
            ) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let name = file.suggestedName ?? url.lastPathComponent
                let size: Int?
                if let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey]
                ) {
                    size = values.fileSize
                } else {
                    size = nil
                }
                if let stored = ContinuityFileStore.store(
                    fileAt: url,
                    id: id,
                    filename: name
                ) {
                    continuation.resume(
                        returning: makeStoredFileResult(
                            stored,
                            originalMime: file.mime
                        )
                    )
                } else {
                    continuation.resume(
                        returning: makeMetadataOnlyFileResult(
                            filename: name,
                            mime: file.mime,
                            size: size,
                            fallbackExtension: url.pathExtension.isEmpty
                                ? fallbackExtension
                                : url.pathExtension
                        )
                    )
                }
            }
        }
    }

    private func loadItem(
        _ provider: NSItemProvider,
        typeIdentifier: String
    ) async -> NSSecureCoding? {
        await withCheckedContinuation { continuation in
            provider.loadItem(
                forTypeIdentifier: typeIdentifier,
                options: nil
            ) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }

    private func stringValue(_ value: NSSecureCoding?) -> String? {
        if let text = value as? String { return text }
        if let text = value as? NSString { return text as String }
        if let data = value as? Data { return String(data: data, encoding: .utf8) }
        return nil
    }

    private func urlValue(_ value: NSSecureCoding?) -> URL? {
        if let url = value as? URL { return url }
        if let url = value as? NSURL { return url as URL }
        if let text = stringValue(value), let url = URL(string: text) {
            return url
        }
        return nil
    }

    private func fileSize(_ url: URL) -> Int? {
        guard let values = try? url.resourceValues(
            forKeys: [.fileSizeKey]
        ) else {
            return nil
        }
        return values.fileSize
    }

    private func formattedSize(_ size: Int?) -> String {
        guard let size else { return "大小未知" }
        return ByteCountFormatter.string(
            fromByteCount: Int64(size),
            countStyle: .file
        )
    }
}

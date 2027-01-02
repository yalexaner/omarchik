import PhotosUI
import SwiftUI

extension ChatComposerView {
    func canTranscribeAndSend(_ chat: Chat) -> Bool {
        let eligibleState: Bool =
            switch voiceController.state {
            case .recording, .pausedCaptured: true
            default: false
            }
        return eligibleState
            && store.connectionState == .connected
            && !store.isProbing
            && !chat.sending
            && chat.run == nil
            && !importing
            && pendingPastes == 0
            && images.count <= maximumDraftImages
            && !store.isIncognito(session.key)
    }

    func triggerTranscribeAndSend() -> Bool {
        let liveChat = store.chat(session.key)
        guard canTranscribeAndSend(liveChat) else { return false }
        voiceController.finishRecordingAndTranscribe(autoSend: true)
        return true
    }

    func canRetryRestorableDraft(_ chat: Chat) -> Bool {
        store.connectionState == .connected && !store.isProbing && !chat.sending && chat.run == nil
    }

    func collapseTrackedSelectionIfNeeded() {
        guard let range = draftTracking.lastSelectionUTF16,
            range.location != NSNotFound, range.location >= 0, range.length > 0
        else { return }
        let collapsed = min(range.location + range.length, (text as NSString).length)
        draftTracking.lastSelectionUTF16 = NSRange(location: collapsed, length: 0)
    }

    func startVoiceDictation() {
        let fallbackRange = NSRange(location: (text as NSString).length, length: 0)
        let anchor = VoiceInsertionAnchor(
            draftInstanceID: draftInstanceID,
            textRevision: textRevision,
            selectionUTF16: draftTracking.lastSelectionUTF16 ?? fallbackRange
        )
        micFocusResignToken &+= 1
        Task { await voiceController.startDictation(anchor: anchor) }
    }

    func commitReadyTranscriptIfPossible(sending: Bool) {
        guard isComposerVisible, case .readyToInsert(_, let transcript) = voiceController.state else { return }
        let wantsAutoSend = voiceController.consumeAutoSendIntentForReadyTranscript()
        guard !sending else { return }
        let insertionRange = ChatComposerVoiceInsertion.resolveInsertionRange(
            anchor: voiceController.insertionAnchor,
            currentDraftInstanceID: draftInstanceID,
            currentTextRevision: textRevision,
            currentSelectionUTF16: draftTracking.lastSelectionUTF16,
            currentTextLengthUTF16: (text as NSString).length
        )
        let result = VoiceTextInsertion.insert(transcript, into: text, selectionUTF16: insertionRange)
        text = result.text
        textRevision &+= 1
        resetDraftID()
        draftTracking.lastSelectionUTF16 = result.selectionUTF16
        voiceController.confirmInsertionCommitted()

        let liveChat = store.chat(session.key)
        let nonBlankTranscript = !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canAutoSendNow =
            wantsAutoSend
            && nonBlankTranscript
            && voiceController.isSceneActive
            && store.isSceneActive
            && !store.isIncognito(session.key)
            && !importing
            && pendingPastes == 0
            && !liveChat.sending
            && liveChat.run == nil
            && composerState(liveChat).canSend(sending: false, importing: false, pendingPastes: 0)
        if canAutoSendNow, submitCurrentDraft() { return }
        pendingSelectionRequest = draftTracking.makeSelectionRequest(selectionUTF16: result.selectionUTF16)
    }

    func claimUnsentDraftIfComposerEmpty() {
        guard isComposerVisible, text.isEmpty, images.isEmpty, !voiceController.state.isRecordingBarVisible else {
            return
        }
        guard let restored = store.claimNextUnsentRestorableDraft(for: session.key) else { return }
        text = restored.text
        images = restored.images
        draftID = restored.draftID
        textRevision &+= 1
        let caret = NSRange(location: (restored.text as NSString).length, length: 0)
        draftTracking.lastSelectionUTF16 = caret
        pendingSelectionRequest = draftTracking.makeSelectionRequest(selectionUTF16: caret)
        sendError = restored.errorMessage ?? sendError
    }

    func handleRestorableDraftPrimaryAction(_ draft: RestorableDraft) {
        switch draft.kind {
        case .inconclusiveAmbiguous:
            retryInconclusiveDraft(draftID: draft.draftID)
        case .unsent:
            guard
                let liveDraft = store.chat(session.key).restorableDrafts.first(where: {
                    $0.draftID == draft.draftID && $0.kind == .unsent
                })
            else { return }
            let merged = ChatComposerDraftMerge.merge(
                liveDraft, into: text, images: images,
                selectionUTF16: draftTracking.lastSelectionUTF16, maxImages: maximumDraftImages
            )
            switch merged {
            case .imageLimitExceeded:
                sendError = "You can attach up to \(maximumDraftImages) images."
            case .merged(let mergedText, let mergedImages, let nextSelection):
                guard store.claimRestorableDraft(liveDraft.draftID, for: session.key) != nil else { return }
                voiceController.disarmAutoSend()
                text = mergedText
                images = mergedImages
                textRevision &+= 1
                resetDraftID()
                if let nextSelection {
                    draftTracking.lastSelectionUTF16 = nextSelection
                    pendingSelectionRequest = draftTracking.makeSelectionRequest(selectionUTF16: nextSelection)
                }
            }
        }
    }

    func retryInconclusiveDraft(draftID: UUID) {
        switch store.admitInconclusiveRecoveryRetry(draftID: draftID, to: session.key) {
        case .alreadyDelivered:
            return
        case .rejected(let error):
            sendError = error.localizedDescription
        case .admitted(let admitted):
            sendError = nil
            dispatchAdmittedSend(admitted)
        }
    }

    @discardableResult
    func submitCurrentDraft() -> Bool {
        let liveChat = store.chat(session.key)
        guard !importing, pendingPastes == 0,
            composerState(liveChat).canSend(
                sending: liveChat.sending, importing: importing, pendingPastes: pendingPastes)
        else { return false }
        sendError = nil
        switch store.admitSend(text: text, images: images, id: draftID, to: session.key) {
        case .rejected(let error):
            sendError = error.localizedDescription
            return false
        case .alreadyDelivered:
            clearComposerAfterAdmission()
            return true
        case .admitted(let admitted):
            clearComposerAfterAdmission()
            dispatchAdmittedSend(admitted)
            return true
        }
    }

    func clearComposerAfterAdmission() {
        text = ""
        images = []
        pendingSelectionRequest = nil
        textRevision &+= 1
        draftGeneration &+= 1
        draftTracking.lastSelectionUTF16 = NSRange(location: 0, length: 0)
        resetDraftID()
    }

    func dispatchAdmittedSend(_ admitted: AdmittedSend) {
        Task {
            do {
                let outcome = try await store.executeAdmittedSend(admitted)
                switch outcome {
                case .accepted: break
                case .ambiguous(let message):
                    if store.connectionVersion == admitted.version { sendError = message }
                case .staleConnection:
                    break
                }
            } catch {
                let delivered = store.chat(session.key).hasObservedDeliveryEvidence(for: admitted.runID)
                if store.connectionVersion == admitted.version, !delivered {
                    sendError = error.localizedDescription
                }
            }
        }
    }

    func updateText(_ value: String) {
        guard text != value else { return }
        text = value
        textRevision &+= 1
        resetDraftID()
    }

    func resetDraftID() {
        draftID = UUID()
        sendError = nil
    }

    func addImages(
        _ data: [Data], origin: ChatAttachment.Origin, overflowed: Bool = false, failedCount: Int = 0
    ) {
        let capacity = max(0, maximumDraftImages - images.count)
        let accepted = data.prefix(capacity)
        for bytes in accepted {
            diagnostics.record(.media(origin, .selected, width: 0, height: 0, bytes: bytes.count))
            images.append(DraftImage(data: bytes, origin: origin))
        }
        if !accepted.isEmpty { resetDraftID() }
        if data.isEmpty || failedCount > 0 {
            diagnostics.record(.media(origin, .rejected, width: 0, height: 0, bytes: 0))
        }
        if data.isEmpty {
            sendError = "No readable image was provided."
        } else if data.count > capacity || overflowed {
            let limit = "You can attach up to \(maximumDraftImages) images."
            sendError = failedCount > 0 ? "Some pasted images couldn’t be read. \(limit)" : limit
        } else if failedCount > 0 {
            sendError = "Some pasted images couldn’t be read."
        }
    }

    func importPhotos(_ selected: [PhotosPickerItem]) async {
        importing = true
        defer {
            selection = []
            importing = false
        }
        var result: [Data] = []
        for item in selected {
            if let data = try? await item.loadTransferable(type: Data.self) { result.append(data) }
        }
        addImages(result, origin: .file)
        if !result.isEmpty, result.count < selected.count { sendError = "Some selected photos couldn’t be opened." }
    }
}

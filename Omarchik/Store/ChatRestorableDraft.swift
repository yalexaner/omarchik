import Foundation

struct RestorableDraft: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case unsent
        case inconclusiveAmbiguous
    }

    let draftID: UUID
    let text: String
    let images: [DraftImage]
    let kind: Kind
    let errorMessage: String?

    var id: UUID { draftID }
}

struct AdmittedSend: Sendable {
    let key: String
    let draftID: UUID
    let runID: String
    let attemptID: UUID
    let version: UUID
    let text: String
    let images: [DraftImage]
    let priorAmbiguous: LocalUserTurn?
    let recoveryKind: RestorableDraft.Kind
}

enum SendAdmission {
    case alreadyDelivered
    case admitted(AdmittedSend)
    case rejected(any Error)
}

extension Chat {
    var needsReconnectRefresh: Bool {
        run != nil
            || !finishedReplies.isEmpty
            || localTurns.contains { $0.state == .ambiguous }
            || restorableDrafts.contains { $0.kind == .inconclusiveAmbiguous }
    }

    mutating func enqueueRestorableDraft(_ draft: RestorableDraft) {
        if let idx = restorableDrafts.firstIndex(where: { $0.draftID == draft.draftID }) {
            let preservedKind: RestorableDraft.Kind =
                restorableDrafts[idx].kind == .inconclusiveAmbiguous ? .inconclusiveAmbiguous : draft.kind
            restorableDrafts[idx] = RestorableDraft(
                draftID: draft.draftID, text: draft.text, images: draft.images,
                kind: preservedKind, errorMessage: draft.errorMessage
            )
            return
        }
        restorableDrafts.append(draft)
    }

    mutating func removeRestorableDraft(draftID: UUID) {
        restorableDrafts.removeAll { $0.draftID == draftID }
    }

    mutating func removeRestorableDraft(runID: String) {
        restorableDrafts.removeAll { $0.draftID.uuidString == runID }
    }

    mutating func enqueueRetiredAmbiguousTurn(_ local: LocalUserTurn, completeAuthoritativeTail: Bool) {
        let candidates = local.candidateRunIDs
        guard !candidates.contains(where: matchesCompletedRun),
            !hasProvenTerminal(for: local.draftID),
            let draftUUID = UUID(uuidString: local.draftID)
        else { return }
        let kind: RestorableDraft.Kind = completeAuthoritativeTail ? .unsent : .inconclusiveAmbiguous
        let notice =
            completeAuthoritativeTail
            ? "Your message couldn’t be confirmed as sent. It was restored to the composer."
            : "Delivery couldn’t be confirmed. Retry sends the original message without duplicating."
        enqueueRestorableDraft(
            RestorableDraft(
                draftID: draftUUID, text: local.text, images: local.draftImages,
                kind: kind, errorMessage: notice
            )
        )
    }

    func hasObservedDeliveryEvidence(for runID: String, inFlightRunID: String? = nil) -> Bool {
        let candidates = candidateRunIDs(for: runID)
        if candidates.contains(where: matchesCompletedRun) || hasProvenTerminal(for: runID) {
            return true
        }
        if isRunActive(candidates: candidates, inFlightRunID: inFlightRunID) {
            return true
        }
        let expectedUserKeys = Set(candidates.map { "\($0):user" })
        let identity = localTurnIdentities.last { $0.draftID == runID || !$0.aliases.isDisjoint(with: candidates) }
        return messages.contains { msg in
            if msg.role == "user" {
                if let key = msg.idempotencyKey, !key.isEmpty, expectedUserKeys.contains(key) { return true }
                if let identity, identity.matchesUser(msg) { return true }
                return false
            }
            return matchesAssistant(msg, candidates: candidates)
        }
    }

    mutating func retireDeliveredRestorableDrafts(inFlightRunID: String?) {
        guard !restorableDrafts.isEmpty else { return }
        let surviving = restorableDrafts.filter { draft in
            !hasObservedDeliveryEvidence(for: draft.draftID.uuidString, inFlightRunID: inFlightRunID)
        }
        restorableDrafts = surviving
    }

    func positiveEvidenceKeys(
        forAmbiguousTurns ambiguousTurns: [LocalUserTurn]
    ) -> (runIDs: Set<String>, userKeys: Set<String>) {
        var runIDs = Set(ambiguousTurns.flatMap(\.candidateRunIDs))
        var userKeys = Set(ambiguousTurns.flatMap(\.expectedUserKeys))
        for draft in restorableDrafts where draft.kind == .inconclusiveAmbiguous {
            let candidates = candidateRunIDs(for: draft.draftID.uuidString)
            runIDs.formUnion(candidates)
            userKeys.formUnion(candidates.map { "\($0):user" })
        }
        return (runIDs, userKeys)
    }
}

extension ChatStore {
    static let maximumDraftImages = 8

    func claimNextUnsentRestorableDraft(for key: String) -> RestorableDraft? {
        guard var current = chats[key],
            let idx = current.restorableDrafts.firstIndex(where: { $0.kind == .unsent })
        else { return nil }
        let claimed = current.restorableDrafts.remove(at: idx)
        if current.error == claimed.errorMessage { current.error = nil }
        chats[key] = current
        return claimed
    }

    func claimRestorableDraft(_ draftID: UUID, for key: String) -> RestorableDraft? {
        guard var current = chats[key],
            let idx = current.restorableDrafts.firstIndex(where: { $0.draftID == draftID })
        else { return nil }
        let claimed = current.restorableDrafts.remove(at: idx)
        if current.error == claimed.errorMessage { current.error = nil }
        chats[key] = current
        return claimed
    }

    func discardRestorableDraft(_ draftID: UUID, in key: String) {
        guard var current = chats[key] else { return }
        let removed = current.restorableDrafts.first { $0.draftID == draftID }
        current.removeRestorableDraft(draftID: draftID)
        if let removed, current.error == removed.errorMessage { current.error = nil }
        chats[key] = current
    }
}

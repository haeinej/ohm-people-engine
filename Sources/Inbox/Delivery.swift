import Foundation
import PeopleBridges

extension LiveAccount {
  var intent: SendIntent? {
    guard connected, status == "Connected", !refreshing, sending == nil,
      let room, !blocked.contains(room.id),
      !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      draft.utf8.count <= 3000, !draft.utf8.contains(0),
      provider != .instagram || draft.unicodeScalars.count <= 1000
    else { return nil }
    return SendIntent(
      generation: generation, owner: owner, provider: provider, room: room, text: draft)
  }

  func confirm(_ approved: SendIntent) async {
    guard !usedApprovals.contains(approved.id), let current = intent,
      approved.owner == current.owner,
      approved.provider == current.provider,
      approved.generation == generation, current.room.route == approved.room.route,
      current.room.id == approved.room.id, current.room.title == approved.room.title,
      current.text == approved.text
    else {
      delivery = "The conversation changed. Review your message again."
      return
    }
    let request = approved.id
    usedApprovals.insert(request)
    sending = request
    delivery = "Sending…"
    draft = ""
    expiry = Task {
      try? await Task.sleep(for: .seconds(110))
      guard !Task.isCancelled, sending == request else { return }
      deliveryTask?.cancel()
      finish(request, "uncertain")
    }
    let job = Task { await dispatchApproved(approved) }
    deliveryTask = job
    await job.value
    if generation == approved.generation, sending == nil { deliveryTask = nil }
  }

  private func dispatchApproved(_ approved: SendIntent) async {
    let request = approved.id
    let target = approved.room.id
    let text = approved.text
    do {
      try check(approved.generation)
      guard sending == request else { return }
      if provider.isDevice {
        guard let worker else { throw BridgeError.disconnected }
        try await worker.sendText(target: target, text: text, request: request, owner: owner)
        return
      } else if let direct {
        try await direct.send(target, text, request)
      } else {
        let child = try makeWorker()
        activeSend = child
        defer {
          if activeSend === child { activeSend = nil }
          Task { await child.close() }
        }
        try await child.sendText(
          target: target, text: text, request: request, owner: owner, session: session)
        let reply = try await child.next(timeout: 100)
        guard try parse(reply)["sent"] as? Bool == true else { throw BridgeError.disconnected }
      }
      try check(approved.generation)
      finish(request, "sent")
      try? await refresh(approved.generation)
    } catch { finish(request, "uncertain") }
  }

  func finish(_ request: UUID, _ result: String) {
    guard sending == request else { return }
    expiry?.cancel()
    expiry = nil
    sending = nil
    switch result {
    case "sent": delivery = "Accepted by \(id)."
    case "rejected": delivery = "Rejected by \(id). Check the conversation before retrying."
    default: delivery = "Delivery unknown. Check the original app before retrying."
    }
  }
}

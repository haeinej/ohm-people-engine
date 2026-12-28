import SwiftUI

@main enum Entry {
  @MainActor static func main() async throws {
    if CommandLine.arguments.contains("--check") {
      try await InboxModel.check()
      return
    }
    NSApplication.shared.setActivationPolicy(.regular)
    InboxApp.main()
  }
}

struct InboxApp: App {
  @State private var model = InboxModel()
  var body: some Scene {
    Window("People · Local demo", id: "demo") {
      InboxView(model: model)
        .onDisappear {
          Task {
            await model.close()
            NSApplication.shared.terminate(nil)
          }
        }
    }.defaultSize(width: 600, height: 560)
  }
}

struct InboxView: View {
  @Bindable var model: InboxModel
  @State private var draft = ""
  @FocusState private var typing: Bool
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text("Sam").font(.title2.weight(.semibold))
          Text(model.joined ? "Team + Chat" : "Separate conversations")
            .font(.callout).foregroundStyle(.secondary)
        }
        Spacer()
        Button(
          model.joined ? "Split chats" : "Link chats",
          systemImage: model.joined ? "link.badge.minus" : "link"
        ) {
          perform { try await model.toggleLink() }
        }.disabled(model.rooms.count != 2 || model.busy)
      }.padding()
      Divider()
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 14) {
            ForEach(model.visible) { row in
              HStack {
                if row.message.mine { Spacer(minLength: 72) }
                VStack(alignment: row.message.mine ? .trailing : .leading, spacing: 4) {
                  Text(row.network).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                  Text(row.message.text)
                    .padding(.vertical, 9).padding(.horizontal, 13)
                    .background(
                      row.message.mine
                        ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                      in: RoundedRectangle(cornerRadius: 16))
                }
                if !row.message.mine { Spacer(minLength: 72) }
              }.id(row.id)
            }
          }.padding()
        }.defaultScrollAnchor(.bottom)
          .onChange(of: model.visible.last?.id) { _, id in
            if let id { proxy.scrollTo(id, anchor: .bottom) }
          }
      }
      Divider()
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Picker("Channel", selection: $model.destination) {
            Text("Team").tag("Team")
            Text("Chat").tag("Chat")
          }.pickerStyle(.segmented).fixedSize().disabled(model.busy)
          Spacer()
          Text("Local only · resets on quit").font(.caption).foregroundStyle(.secondary)
        }
        HStack {
          TextField("Write a local message", text: $draft).textFieldStyle(.roundedBorder)
            .focused($typing).onSubmit(submit)
          Button("Add to \(model.destination)", action: submit).buttonStyle(.borderedProminent)
            .disabled(model.busy || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        if let error = model.error { Text(error).foregroundStyle(.red) }
      }.padding()
    }.frame(minWidth: 460, minHeight: 400)
      .task {
        NSApplication.shared.activate()
        perform { try await model.start() }
      }
  }

  private func submit() {
    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    let channel = model.destination
    perform {
      try await model.append(text, to: channel, mine: true)
      if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
      typing = true
    }
  }

  private func perform(_ action: @escaping @MainActor () async throws -> Void) {
    guard !model.busy else { return }
    model.busy = true
    model.error = nil
    Task {
      defer { model.busy = false }
      do { try await action() } catch {
        model.error = "Local operation failed. Check the engine build and message size."
      }
    }
  }
}

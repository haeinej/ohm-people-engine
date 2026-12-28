import PeopleBridges
import SwiftUI

@main enum Entry {
  @MainActor static func main() async throws {
    #if DEBUG
      if CommandLine.arguments.contains("--check-live") {
        try await LiveChecks.run()
        return
      }
    #endif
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
  @State private var accounts = BridgeProvider.allCases.map {
    LiveAccount(
      $0,
      root: Bundle.main.bundleURL.pathExtension == "app"
        ? Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        : URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
  }
  @State private var selection: String? = "Local demo"
  var body: some Scene {
    Window("People Inbox", id: "inbox") {
      NavigationSplitView {
        List(selection: $selection) {
          Label("Local demo", systemImage: "bubble.left.and.bubble.right").tag("Local demo")
          Section("Accounts") {
            ForEach(accounts) { account in
              HStack {
                Image(
                  systemName: account.connected
                    ? "checkmark.circle.fill" : account.joining ? "clock" : "circle"
                )
                .foregroundStyle(account.connected ? Color.green : Color.secondary)
                Text(account.id)
                Spacer()
                if account.connected {
                  Text(String(account.rooms.count)).foregroundStyle(.secondary).monospacedDigit()
                }
              }.tag(account.id)
            }
          }
        }.navigationSplitViewColumnWidth(min: 180, ideal: 204, max: 260)
      } detail: {
        if let account = accounts.first(where: { $0.id == selection }) {
          ServicePane(account: account).id(account.id)
        } else {
          InboxView(model: model)
        }
      }
      .frame(minWidth: 950, minHeight: 590)
      .onAppear { NSApplication.shared.activate() }
      #if DEBUG
        .task {
          guard CommandLine.arguments.contains("--check-ui") else { return }
          for _ in 0..<60 {
            if model.rooms.count == 2 { break }
            try? await Task.sleep(for: .milliseconds(100))
          }
          guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
            window.frame.width >= 900
          else { exit(2) }
          for item in accounts {
            selection = item.id
            try? await Task.sleep(for: .milliseconds(120))
            guard selection == item.id, !item.connected, !item.joining else { exit(3) }
          }
          guard model.rooms.count == 2, accounts.count == 15 else { exit(4) }
          await model.close()
          print("SwiftUI window: local demo and 15 service panes, no automatic sign-in OK")
          NSApplication.shared.terminate(nil)
        }
      #endif
      .onDisappear {
        let shutdown = accounts.map { $0.stop() }
        Task {
          for job in shutdown { await job.value }
          await model.close()
          NSApplication.shared.terminate(nil)
        }
      }
    }.defaultSize(width: 1080, height: 720)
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

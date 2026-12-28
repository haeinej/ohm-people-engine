import CoreImage.CIFilterBuiltins
import PeopleBridges
import PeopleSDK
import SwiftUI

struct ServicePane: View {
  @Bindable var account: LiveAccount
  @State private var values = [String: String]()
  @State private var approval: SendIntent?
  @State private var disconnect = false
  @State private var file: URL?
  @State private var agreed = false
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text(account.id).font(.title2.weight(.semibold))
          Text(account.status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
        }
        Spacer()
        if account.connected && !account.provider.isDevice {
          Button("Refresh", systemImage: "arrow.clockwise") {
            let ticket = account.generation
            Task {
              do { try await account.refresh(ticket) } catch {
                account.fail(ticket, "Refresh failed. Sign in again.")
              }
            }
          }.disabled(account.refreshing || account.sending != nil)
        }
        if account.connected || account.joining {
          Button(account.connected ? "Disconnect" : "Cancel") {
            if account.connected { disconnect = true } else { account.stop() }
          }
        }
      }.padding()
      Divider()
      if let warning = account.warning { Text(warning).foregroundStyle(.orange).padding(8) }
      if account.connected {
        inbox
      } else if let web = account.web {
        HStack {
          Label(web.host, systemImage: "lock")
          Text("Private window · Connect shares this session with your local worker.").font(
            .caption
          ).foregroundStyle(.secondary)
          Spacer()
          Button("Connect") { Task { await account.finishWeb() } }.buttonStyle(.borderedProminent)
        }.padding(12)
        LoginPage(web: web).id(ObjectIdentifier(web))
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if account.joining { challenge } else { setup }
          }.textFieldStyle(.roundedBorder).padding(24).frame(maxWidth: 480)
        }.frame(maxWidth: .infinity)
      }
    }
    .alert("Disconnect \(account.id)?", isPresented: $disconnect) {
      Button("Disconnect", role: .destructive) {
        account.stop()
        agreed = false
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This clears the local session. Revoke any paired device in the original app.")
    }
    .alert(
      "Send via \(account.id)?",
      isPresented: Binding(get: { approval != nil }, set: { if !$0 { approval = nil } }),
      presenting: approval
    ) { intent in
      Button("Send") {
        approval = nil
        Task { await account.confirm(intent) }
      }
      Button("Cancel", role: .cancel) { approval = nil }
    } message: { intent in
      Text(
        "From \(intent.owner)\nTo \(intent.room.title) \(intent.room.group ? "(group)" : "")\n\(intent.room.id)\n\n\(intent.text)"
      )
    }
  }

  @ViewBuilder var setup: some View {
    Text("Connect \(account.id)").font(.title.weight(.medium))
    let p = account.provider
    if p == .telegram {
      Text("Use your own Telegram API credentials, then scan the QR code on your phone.")
      Link("Get API credentials", destination: URL(string: "https://my.telegram.org/apps")!)
      TextField("API ID", text: entry("api"))
      SecureField("API hash", text: entry("hash"))
    } else if p == .matrix {
      Text("Use a dedicated account. Only joined, unencrypted rooms with recent text are shown.")
      TextField("https://your-homeserver", text: entry("server"))
      TextField("Matrix user ID", text: entry("user"))
      SecureField("Access token", text: entry("token"))
    } else if p == .iMessage {
      Text(
        "Sign in with Messages on this Mac first. Select your own Messages database. This app reads recent plain text for the account you specify. Sending uses Messages automation."
      )
      Text(
        "macOS may require Full Disk Access and Automation permission. SMS and attributed-only messages are excluded."
      ).foregroundStyle(.secondary)
      TextField("Account login recorded by Messages", text: entry("user"))
      Button(file == nil ? "Choose Messages chat.db…" : "Selected chat.db") {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message =
          "Choose your Mac’s ~/Library/Messages/chat.db. Use Command-Shift-G to enter the path."
        if panel.runModal() == .OK { file = panel.url }
      }
    } else if p.isDevice {
      Text("Pair a separate test account. The provider may request a QR scan or sign-in details.")
      Text(
        "A new device can affect other sessions. Remove the linked device in the official app after testing."
      ).foregroundStyle(.orange)
    } else {
      Text(
        "Sign in on the provider’s site in a separate private window. Your regular browser profile stays separate."
      )
    }
    if missing {
      Text(
        p == .signal
          ? "Build Embedded with SIGNAL_LIB_DIR set to your verified Signal library folder, then reopen this app."
          : "This worker is missing. Run ./scripts/start.sh from the checkout."
      ).foregroundStyle(.orange)
    }
    Divider()
    Text(
      "Developer preview · This session uses temporary local storage. Closing the app clears access on this Mac. Remote sessions can remain active."
    ).font(.callout).foregroundStyle(.secondary)
    Toggle("I authorize this connection and reading this account’s messages.", isOn: $agreed)
    Button("Continue") {
      account.start(values: values, file: file)
      values.removeAll()
      agreed = false
    }.disabled(!ready || missing || !agreed).buttonStyle(.borderedProminent).controlSize(.large)
  }

  func entry(_ key: String) -> Binding<String> {
    Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })
  }
  func challengeField(_ key: String) -> Binding<String> {
    Binding(get: { account.fieldValues[key] ?? "" }, set: { account.fieldValues[key] = $0 })
  }
  var missing: Bool {
    let p = account.provider
    if p == .matrix || p == .iMessage { return false }
    if p == .signal
      && !FileManager.default.fileExists(
        atPath: account.workerDirectory.appendingPathComponent("signal.enabled").path)
    {
      return true
    }
    return !FileManager.default.isExecutableFile(atPath: account.executable.path)
  }

  var ready: Bool {
    switch account.provider {
    case .telegram: return (Int(values["api"] ?? "") ?? 0) > 0 && !(values["hash"] ?? "").isEmpty
    case .matrix: return ["server", "user", "token"].allSatisfy { !(values[$0] ?? "").isEmpty }
    case .iMessage: return file != nil && !(values["user"] ?? "").isEmpty
    default: return true
    }
  }

  @ViewBuilder var challenge: some View {
    if let image = qrImage {
      Image(nsImage: image).interpolation(.none).resizable().scaledToFit()
        .frame(width: 280, height: 280).padding(16).background(
          .white, in: RoundedRectangle(cornerRadius: 16))
    }
    if let code = account.code { Text(code).font(.title.monospacedDigit()) }
    if account.passwordRequired {
      SecureField("Telegram password", text: challengeField("password"))
      Button("Verify") { account.submit(account.fieldValues) }.buttonStyle(.borderedProminent)
    } else if !account.fields.isEmpty {
      ForEach(account.fields) { field in
        let binding = challengeField(field.id)
        if field.kind == "select", let options = field.Options {
          Picker(field.name, selection: binding) {
            ForEach(options, id: \.self) { Text($0).tag($0) }
          }
        } else if ["email", "phone_number", "username", "domain", "url"].contains(field.kind) {
          TextField(field.name, text: binding)
        } else {
          SecureField(field.name, text: binding)
        }
      }
      Button("Continue") { account.submit(account.fieldValues) }
        .disabled(
          account.fields.contains { !$0.Optional && (account.fieldValues[$0.id] ?? "").isEmpty }
        )
        .buttonStyle(.borderedProminent)
    } else if account.qr == nil && account.qrText == nil && account.code == nil {
      ProgressView().controlSize(.small)
    }
  }

  var qrImage: NSImage? {
    if let data = account.qr { return NSImage(data: data) }
    guard let payload = account.qrText, payload.utf8.count <= 2048 else { return nil }
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(payload.utf8)
    guard let image = filter.outputImage else { return nil }
    let rep = NSCIImageRep(ciImage: image)
    let output = NSImage(size: rep.size)
    output.addRepresentation(rep)
    return output
  }

  var inbox: some View {
    HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 0) {
        Text(account.owner).font(.caption).lineLimit(1).padding(12)
        Divider()
        List(
          selection: Binding<String?>(
            get: { account.selected }, set: { if let key = $0 { account.choose(key) } })
        ) {
          ForEach(account.rooms) { room in
            VStack(alignment: .leading, spacing: 4) {
              Text(room.title).lineLimit(1)
              Text(room.id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }.padding(.vertical, 3).tag(room.id)
          }
        }
      }.frame(width: 220)
      Divider()
      if let room = account.room {
        VStack(spacing: 0) {
          HStack {
            Text(room.title).font(.headline)
            Spacer()
            if room.group { Text("Group").foregroundStyle(.secondary) }
          }.padding()
          Divider()
          ScrollViewReader { proxy in
            ScrollView {
              LazyVStack(spacing: 10) {
                if account.more {
                  Button("Load earlier") { Task { try? await account.load(older: true) } }
                }
                ForEach(account.messages, id: \.cursor.id) { row in
                  HStack {
                    if row.mine { Spacer(minLength: 50) }
                    Text(row.text.isEmpty ? "[Attachment]" : row.text).textSelection(.enabled)
                      .padding(10).background(
                        row.mine ? Color.accentColor.opacity(0.17) : Color.secondary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 13))
                    if !row.mine { Spacer(minLength: 50) }
                  }.id(row.cursor.id)
                }
              }.padding()
            }.defaultScrollAnchor(.bottom).onChange(of: account.messages.last?.cursor.id) {
              _, last in
              if let last { proxy.scrollTo(last, anchor: .bottom) }
            }
          }.id(room.route)
          Divider()
          if !account.delivery.isEmpty { Text(account.delivery).font(.callout).padding(8) }
          if account.blocked.contains(room.id) {
            Text("Read only").padding()
          } else {
            HStack {
              TextField("Message via \(account.id)", text: $account.draft, axis: .vertical)
                .lineLimit(1...5).textFieldStyle(.roundedBorder)
              Button("Review send") { approval = account.intent }.disabled(account.intent == nil)
                .buttonStyle(.borderedProminent)
            }.padding()
          }
        }
      } else {
        ContentUnavailableView(
          account.refreshing ? "Loading conversations" : "No recent conversations",
          systemImage: "tray",
          description: Text("Messages appear after the provider supplies history or a new message.")
        )
      }
    }
  }
}

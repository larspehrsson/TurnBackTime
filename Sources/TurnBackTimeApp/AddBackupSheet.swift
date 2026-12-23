import SwiftUI
import TurnBackTimeCore

struct AddBackupSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = Host.current().localizedName ?? "Mac"
    @State private var folders = FolderSelection()
    @State private var followLinks = false
    @State private var destination: String?
    /// Backups that are in that folder already.
    @State private var existing: [String] = []
    @State private var login: NetworkLogin?
    @State private var connecting = false
    @State private var encrypt = true
    @State private var password = ""
    @State private var again = ""
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("What to back up").font(.headline)
                    FolderPicker(selection: $folders, followLinks: $followLinks)
                }
                .padding(16)
                Divider()
                Form {
                    Section("Name") { TextField("Name", text: $name).labelsHidden() }
                    Section {
                        Text(destination.map(OverviewTab.short) ?? "No folder chosen").foregroundStyle(destination == nil ? .secondary : .primary)
                        HStack {
                            Button("Choose Folder…") { chooseFolder(nil) }
                            Button("Network Drive…") { connecting = true }
                        }
                        ForEach(existing, id: \.self) { path in
                            // Computers that share a backup store what they have in common once.
                            Button("Use “\(((path as NSString).lastPathComponent as NSString).deletingPathExtension)” That Is Here…") {
                                dismiss()
                                DispatchQueue.main.async { model.sheet = .connect(path) }
                            }
                        }
                    } header: { Text("Where to keep it") } footer: {
                        Text(login?.tested == false
                            ? "The password wasn't tested, because this Mac is connected to \(login!.share.host) already. You can test it later under Connection in the options."
                            : "Use “Network Drive” to log in to a NAS or file server. TurnBackTime then connects to it by itself.").foregroundStyle(.secondary)
                    }
                    Section {
                        Toggle("Encrypt", isOn: $encrypt)
                        if encrypt {
                            SecureField("Password", text: $password)
                            SecureField("Again", text: $again)
                        }
                    } footer: {
                        if encrypt { PasswordAdvice() } else {
                            Label("Anyone who can open the destination can read your files.", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(width: 350)
            }
            Divider()
            HStack {
                if let hint = problem ?? hint { Text(hint).foregroundStyle(problem == nil ? Color.secondary : .red).lineLimit(2) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create") { create() }.keyboardShortcut(.defaultAction).disabled(hint != nil || busy)
            }
            .padding(14)
        }
        .frame(width: 860, height: 560)
        .sheet(isPresented: $connecting) {
            NetworkSheet { new in
                login = new
                if let folder = new.folder { use(folder) } else { DispatchQueue.main.async { chooseFolder(new.point) } }
            }
        }
    }

    private func chooseFolder(_ start: String?) {
        use(BackupModel.chooseFolder(message: "Choose where to keep the backup, such as a folder on a network drive", prompt: "Choose", startingAt: start) ?? destination)
    }

    private func use(_ folder: String?) {
        destination = folder
        existing = folder.map(Repository.backups) ?? []
    }

    private var hint: String? {
        if folders.included.isEmpty { return "Tick at least one folder." }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if destination == nil { return "Choose where to keep the backup." }
        if encrypt && password.isEmpty { return "Choose a password." }
        if encrypt && password != again { return "The passwords aren't the same yet." }
        return nil
    }

    private func create() {
        let name = name.trimmingCharacters(in: .whitespaces)
        var config = BackupConfig(name: name, destination: destination! + "/\(name).turnbacktime", sources: folders.included.sorted(),
                                  excludedPaths: folders.excluded.sorted(), followLinks: followLinks)
        // Only if the folder that was chosen in the end is really on that drive.
        config.share = login.flatMap { $0.share.matching(config.destination, at: $0.point) }
        let login = config.share == nil ? nil : login
        let password = encrypt ? password : nil, home = model.home
        busy = true
        problem = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                if let login { try home.saveNetworkPassword(login.password, for: login.share) }
                _ = try Repository.create(config, password: password, home: home)
            }
            DispatchQueue.main.async {
                busy = false
                switch result {
                case .success:
                    model.reload(select: name)
                    dismiss()
                case .failure(let error): problem = "\(error)"
                }
            }
        }
    }
}

struct NetworkLogin {
    var share: NetworkShare
    var password: String
    /// Whether the password could be tried.
    var tested: Bool
    /// Where the drive shows up on this Mac.
    var point: String
    /// The folder on it that was part of the address. Nil when there was none.
    var folder: String?
}

/// Logs in to a network drive.
struct NetworkSheet: View {
    var done: (NetworkLogin) -> Void
    @Environment(\.dismiss) private var dismiss
    @State var address = ""
    @State private var user = NSUserName()
    /// What we filled in as the user name. Something else was typed, and stays.
    @State private var suggested = NSUserName()
    @State private var password = ""
    @State var problem: String?
    /// Connected, but the folder in the address isn't there.
    @State var missing: NetworkLogin?
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Address", text: $address, prompt: Text("nas/backups"))
                        .onChange(of: address) {
                            let new = NetworkShare.user(for: address) ?? NSUserName()
                            if user == suggested { user = new }
                            suggested = new
                        }
                    TextField("User name", text: $user)
                    SecureField("Password", text: $password)
                } header: { Text("Connect to a network drive") } footer: {
                    Text("The address is the name of the server and the shared folder, and a folder in it if you like. The password is kept in the Keychain of this Mac.").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let problem {
                    Text(problem).foregroundStyle(.red).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                } else if let missing {
                    Text("There is no folder “\(missing.share.path)” on \(missing.share.host)/\(missing.share.share) yet.").lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let missing {
                    Button("Create Folder") { create(missing) }.keyboardShortcut(.defaultAction).disabled(busy)
                } else {
                    Button("Connect") { connect() }.keyboardShortcut(.defaultAction).disabled(address.isEmpty || user.isEmpty || password.isEmpty || busy)
                }
            }
            .padding(14)
        }
        .frame(width: 460, height: 310)
        .onChange(of: [address, user, password]) { (missing, problem) = (nil, nil) }
    }

    private func connect() {
        guard let share = NetworkShare(address: address, user: user.trimmingCharacters(in: .whitespaces)) else {
            problem = "Write the address as server/folder, such as nas/backups."
            return
        }
        let password = password
        run {
            let (tested, point) = try share.logIn(password: password)
            var login = NetworkLogin(share: share, password: password, tested: tested, point: point)
            if !share.path.isEmpty { login.folder = try share.folder(at: point) }
            return login
        }
    }

    private func create(_ login: NetworkLogin) {
        run {
            var login = login
            login.folder = try login.share.createFolder(at: login.point)
            return login
        }
    }

    private func run(_ body: @escaping () throws -> NetworkLogin) {
        busy = true
        problem = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result(catching: body)
            DispatchQueue.main.async {
                busy = false
                switch result {
                case .success(let login) where login.folder == nil && !login.share.path.isEmpty: missing = login
                case .success(let login):
                    dismiss()
                    done(login)
                case .failure(let error): problem = "\(error)"
                }
            }
        }
    }
}

/// Uses a backup that exists: as one more computer, or in place of one that is in it.
struct ConnectSheet: View {
    var path: String
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var needsPassword = false
    @State private var busy = true
    @State private var problem: String?
    /// Nil until it is known.
    @State var computers: [Computer]?
    /// The computer to replace. Nil to add this Mac.
    @State private var replaced: Int64?
    @State private var folders = FolderSelection()
    @State private var followLinks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Use “\((path as NSString).lastPathComponent)” on this Mac").font(.headline)
            if let computers { choice(computers) } else if needsPassword {
                SecureField("Password of this backup", text: $password).onSubmit { connect(.ask) }
            }
            if busy { HStack { ProgressView().controlSize(.small); Text("Loading the catalog…") } }
            if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(computers == nil ? "Continue" : replaced == nil ? "Add This Mac" : "Replace") { connect(role) }
                    .keyboardShortcut(.defaultAction).disabled(!isReady)
            }
        }
        .padding(20)
        .frame(width: computers == nil ? 440 : 560)
        .onAppear { if computers == nil { connect(.ask) } else { busy = false } }
    }

    private func choice(_ computers: [Computer]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $replaced) {
                Text("Add this Mac, next to \(computers.map { "“\($0.name)”" }.formatted(.list(type: .and)))").tag(Int64?.none)
                ForEach(computers) { Text("Replace “\($0.name)” by this Mac").tag(Int64?.some($0.id)) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if let replaced, let c = computers.first(where: { $0.id == replaced }) {
                Text("This Mac goes on with the folders and versions of “\(c.name)”. Choose this for a new Mac that takes the place of the old one: “\(c.name)” can't back up here any more.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Files that the computers have in common are stored only once. Anyone who has the password can see and recover the files of every computer in it.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                FolderPicker(selection: $folders, followLinks: $followLinks).frame(height: 300)
            }
        }
    }

    private var isReady: Bool {
        if busy { return false }
        guard computers != nil else { return !needsPassword || !password.isEmpty }
        return replaced != nil || !folders.included.isEmpty
    }

    private var role: Role {
        guard computers != nil else { return .ask }
        return replaced.map { .continuing($0) } ?? .new(sources: folders.included.sorted(), excludedPaths: folders.excluded.sorted(), followLinks: followLinks)
    }

    private func connect(_ role: Role) {
        busy = true
        problem = nil
        let home = model.home, password = needsPassword ? password : nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Repository.connect(to: path, password: password, as: role, home: home).config.name }
            DispatchQueue.main.async {
                busy = false
                switch result {
                case .success(let name):
                    model.reload(select: name)
                    dismiss()
                case .failure(is PasswordNeeded): needsPassword = true
                case .failure(let choice as ChooseComputer): computers = choice.computers
                case .failure(let error): problem = "\(error)"
                }
            }
        }
    }
}

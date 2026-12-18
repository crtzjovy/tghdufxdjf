import SwiftUI
import CryptoKit
import AVFoundation

// The soft 120 Hz hum heard each time the lamp cord is pulled (a tiny WAV built in memory).
private enum Hum {
    private static var player: AVAudioPlayer?
    static func play() {
        let rate = 44100
        let n = Int(Double(rate) * 0.38)
        var pcm = [Int16]()
        pcm.reserveCapacity(n)
        for i in 0..<n {
            let t = Double(i) / Double(rate)
            let env = t < 0.06 ? t / 0.06 : max(0.0, 1.0 - (t - 0.06) / 0.32)
            pcm.append(Int16(sin(2.0 * Double.pi * 120.0 * t) * env * env * 0.3 * 32767.0))
        }
        let bytes = n * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + bytes))
        d.append(contentsOf: Array("WAVE".utf8)); d.append(contentsOf: Array("fmt ".utf8))
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(bytes))
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        try? AVAudioSession.sharedInstance().setCategory(.ambient)
        try? AVAudioSession.sharedInstance().setActive(true)
        player = try? AVAudioPlayer(data: d)
        player?.volume = 0.6
        player?.play()
    }
}

// The five lamp colours. The one chosen on the login screen becomes the app's accent colour.
enum LampColor: Int, CaseIterable {
    case amber, cyan, pink, green, white

    var color: Color {
        switch self {
        case .amber: return Color(red: 0.96, green: 0.65, blue: 0.14)
        case .cyan:  return Color(red: 0.00, green: 0.82, blue: 0.90)
        case .pink:  return Color(red: 0.93, green: 0.18, blue: 0.40)
        case .green: return Color(red: 0.13, green: 0.77, blue: 0.37)
        case .white: return Color(red: 0.78, green: 0.84, blue: 0.96)
        }
    }

    static var saved: LampColor {
        LampColor(rawValue: UserDefaults.standard.integer(forKey: "nector.lamp")) ?? .amber
    }
}

// Local account kept on this phone only (password stored as a SHA-256 hash).
enum Account {
    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static var exists: Bool { !Prefs.get("nector.user").isEmpty }
    static func create(user: String, pass: String) {
        Prefs.set("nector.user", user)
        Prefs.set("nector.pass", hash(pass))
    }
    static func check(user: String, pass: String) -> Bool {
        Prefs.get("nector.user").lowercased() == user.lowercased() && Prefs.get("nector.pass") == hash(pass)
    }
    static func reset() {
        Prefs.set("nector.user", "")
        Prefs.set("nector.pass", "")
    }
}

private struct Dome: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        p.addCurve(to: CGPoint(x: r.midX, y: r.minY),
                   control1: CGPoint(x: r.minX, y: r.minY + r.height * 0.25),
                   control2: CGPoint(x: r.minX + r.width * 0.25, y: r.minY))
        p.addCurve(to: CGPoint(x: r.maxX, y: r.maxY),
                   control1: CGPoint(x: r.maxX - r.width * 0.25, y: r.minY),
                   control2: CGPoint(x: r.maxX, y: r.minY + r.height * 0.25))
        p.closeSubpath()
        return p
    }
}

// Desk lamp with a jointed arm, a dome shade and a pull cord. Each pull of the cord calls onPull.
private struct LampView: View {
    let on: Bool
    let color: Color
    let onPull: () -> Void
    @State private var pull: CGFloat = 0
    private let gold = Color(red: 0.84, green: 0.66, blue: 0.27)
    private let steel = Color(red: 0.13, green: 0.15, blue: 0.18)

    private func joint(_ x: CGFloat, _ y: CGFloat) -> some View {
        Circle().fill(steel)
            .overlay(Circle().stroke(gold, lineWidth: 3.5))
            .frame(width: 15, height: 15)
            .position(x: x, y: y)
    }

    var body: some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 112, y: 122))
                p.addLine(to: CGPoint(x: 168, y: 150))
                p.addLine(to: CGPoint(x: 330, y: 300))
                p.addLine(to: CGPoint(x: 60, y: 300))
                p.closeSubpath()
            }
            .fill(LinearGradient(colors: [color.opacity(0.5), color.opacity(0)], startPoint: .top, endPoint: .bottom))
            .blur(radius: 6)
            .opacity(on ? 1 : 0)

            Ellipse().fill(Color.black.opacity(0.5)).frame(width: 130, height: 16)
                .blur(radius: 4).position(x: 95, y: 290)
            Ellipse().fill(steel)
                .overlay(Ellipse().stroke(Color.white.opacity(0.12), lineWidth: 1))
                .frame(width: 104, height: 14).position(x: 95, y: 282)

            Path { p in
                p.move(to: CGPoint(x: 95, y: 274))
                p.addLine(to: CGPoint(x: 62, y: 196))
            }
            .stroke(steel, style: StrokeStyle(lineWidth: 7, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 62, y: 196))
                p.addLine(to: CGPoint(x: 112, y: 130))
            }
            .stroke(Color(white: 0.06), style: StrokeStyle(lineWidth: 4, lineCap: .round))
            joint(95, 274)
            joint(62, 196)

            ZStack {
                Dome()
                    .fill(LinearGradient(colors: [Color(white: 0.17), Color(white: 0.05)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 124, height: 72)
                Ellipse().fill(on ? color : Color(white: 0.2))
                    .overlay(Ellipse().stroke(gold, lineWidth: 2))
                    .frame(width: 124, height: 26)
                    .shadow(color: on ? color.opacity(0.8) : .clear, radius: 14)
                    .offset(y: 36)
                Circle().fill(Color.white.opacity(on ? 0.9 : 0))
                    .frame(width: 14, height: 14).blur(radius: 3)
                    .offset(y: 36)
            }
            .rotationEffect(.degrees(14))
            .position(x: 128, y: 100)

            Path { p in
                p.move(to: CGPoint(x: 119, y: 135))
                p.addLine(to: CGPoint(x: 119, y: 205 + pull))
            }
            .stroke(gold, lineWidth: 1.5)

            ZStack {
                Circle().fill(color.opacity(on ? 0.35 : 0)).frame(width: 26, height: 26)
                Capsule().fill(gold).frame(width: 8, height: 15)
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .position(x: 119, y: 215 + pull)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in pull = max(0, min(40, v.translation.height)) }
                    .onEnded { _ in
                        if pull > 22 {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onPull()
                        }
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) { pull = 0 }
                    }
            )

            Text("Pull to turn on")
                .font(.caption2).foregroundColor(Theme.muted)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.black.opacity(0.35))
                .clipShape(Capsule())
                .opacity(on ? 0 : 1)
                .position(x: 215, y: 222)
        }
        .frame(width: 300, height: 310)
    }
}

private struct Dust: View {
    let on: Bool
    let color: Color
    var body: some View {
        GeometryReader { g in
            ForEach(0..<26, id: \.self) { i in
                Circle()
                    .fill(on ? color.opacity(0.55) : Color.white.opacity(0.12))
                    .frame(width: i % 3 == 0 ? 3 : 2, height: i % 3 == 0 ? 3 : 2)
                    .position(x: g.size.width * CGFloat((i * 37) % 100) / 100,
                              y: g.size.height * CGFloat((i * 59 + 13) % 100) / 100)
            }
        }
        .allowsHitTesting(false)
    }
}

private enum LoginMode { case signIn, signUp }

struct LampLoginView: View {
    @EnvironmentObject var store: Store
    @State private var on = false
    @State private var mode: LoginMode = Account.exists ? .signIn : .signUp
    @State private var user = ""
    @State private var password = ""
    @State private var showPass = false
    @State private var remember = true
    @State private var error = ""

    private var c: Color { store.lamp.color }
    private var onColor: Color { store.lamp == .pink ? Color.white : Color.black }

    var body: some View {
        ZStack {
            Color(red: 0.055, green: 0.063, blue: 0.060).ignoresSafeArea()
            c.opacity(on ? 0.10 : 0).ignoresSafeArea()
            RadialGradient(colors: [c.opacity(on ? 0.38 : 0), .clear],
                           center: UnitPoint(x: 0.3, y: 0.18), startRadius: 10, endRadius: 520)
                .ignoresSafeArea()
            Dust(on: on, color: c).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 8) {
                    LampView(on: on, color: c, onPull: pullCord)
                        .padding(.top, 6)
                    card
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 30)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .animation(.easeInOut(duration: 0.4), value: on)
        .animation(.easeInOut(duration: 0.4), value: store.lamp)
    }

    // Each pull: off -> light on -> next colour ... -> after the last colour the light goes off.
    private func pullCord() {
        Hum.play()
        if !on { on = true; return }
        let all = LampColor.allCases
        if let i = all.firstIndex(of: store.lamp), i + 1 < all.count {
            store.lamp = all[i + 1]
        } else {
            on = false
            store.lamp = all[0]
        }
    }

    private var hairline: some View {
        Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)
    }

    private func label(_ t: String) -> some View {
        Text(t).font(.footnote.weight(.medium)).foregroundColor(Color.white.opacity(0.9))
    }

    private func field<Content: View>(icon: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.footnote).foregroundColor(Theme.muted).frame(width: 18)
            content()
        }
        .padding(12)
        .background(Color.black.opacity(0.35))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func tab(_ t: String, _ m: LoginMode) -> some View {
        Button {
            mode = m
            error = ""
        } label: {
            VStack(spacing: 6) {
                Text(t)
                    .font(.footnote.weight(mode == m ? .semibold : .regular))
                    .foregroundColor(mode == m ? Color.white : Theme.muted)
                Rectangle().fill(mode == m ? c : Color.clear).frame(height: 2)
            }
        }
        .buttonStyle(.plain)
    }

    private func socialButton<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Button {
            error = "Social sign-in is not set up in this app yet. Use a username and password."
        } label: {
            content()
                .foregroundColor(Color.white.opacity(0.85))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Color.black.opacity(0.35))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.08), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("NECTOR").font(.caption2.bold()).tracking(2.5).foregroundColor(c)
                Spacer()
                Circle().fill(c).frame(width: 6, height: 6)
            }
            Text(mode == .signIn ? "Welcome" : "Sign Up")
                .font(.system(size: 32, weight: .regular, design: .serif))
                .foregroundColor(Color.white)
            Text(mode == .signIn ? "Sign in to continue to your account" : "Create an account to get started")
                .font(.footnote).foregroundColor(Theme.muted)

            VStack(spacing: 0) {
                HStack(spacing: 22) {
                    tab("Sign In", .signIn)
                    tab("Sign Up", .signUp)
                    Spacer()
                }
                hairline
            }

            label("Username or Email")
            field(icon: "person") {
                TextField("Enter username or email", text: $user)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            HStack {
                label("Password")
                Spacer()
                if mode == .signIn && Account.exists {
                    Button("Forgot?") {
                        Account.reset()
                        mode = .signUp
                        password = ""
                        error = "Account reset. Create a new one."
                    }
                    .font(.caption.bold()).foregroundColor(c)
                }
            }
            field(icon: "lock") {
                if showPass {
                    TextField("Enter password", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } else {
                    SecureField("Enter password", text: $password)
                }
                Button { showPass.toggle() } label: {
                    Image(systemName: showPass ? "eye.slash" : "eye").foregroundColor(Theme.muted)
                }
            }

            Button { remember.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: remember ? "checkmark.square.fill" : "square")
                        .foregroundColor(remember ? c : Theme.muted)
                    Text("Remember me").font(.footnote).foregroundColor(Color.white.opacity(0.85))
                }
            }
            .buttonStyle(.plain)

            if !error.isEmpty {
                Text(error).font(.footnote).foregroundColor(Theme.danger)
            }

            Button(action: submit) {
                Text((mode == .signIn ? "Sign In" : "Create Account") + "  \u{2192}")
                    .bold()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(c)
                    .foregroundColor(onColor)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            HStack(spacing: 10) {
                hairline
                Text("OR CONTINUE WITH").font(.system(size: 10, weight: .semibold)).tracking(1.5).foregroundColor(Theme.muted).fixedSize()
                hairline
            }

            HStack(spacing: 10) {
                socialButton { Text("G").font(.headline.bold()) }
                socialButton { Image(systemName: "chevron.left.forwardslash.chevron.right") }
                socialButton { Image(systemName: "apple.logo") }
            }
        }
        .padding(18)
        .background(Color(red: 0.10, green: 0.12, blue: 0.12).opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(c.opacity(on ? 0.35 : 0.08), lineWidth: 1))
        .shadow(color: c.opacity(on ? 0.25 : 0), radius: 24)
        .opacity(on ? 1 : 0)
        .scaleEffect(on ? 1 : 0.96)
        .blur(radius: on ? 0 : 8)
        .offset(y: on ? 0 : 24)
        .allowsHitTesting(on)
    }

    private func submit() {
        let u = user.trimmingCharacters(in: .whitespaces)
        if u.isEmpty || password.count < 4 {
            error = "Enter a name and a password of at least 4 characters."
            return
        }
        if mode == .signUp {
            Account.create(user: u, pass: password)
            finish(u)
        } else if !Account.exists {
            error = "No account yet. Use Sign Up first."
        } else if Account.check(user: u, pass: password) {
            finish(u)
        } else {
            error = "Wrong name or password."
        }
    }

    private func finish(_ u: String) {
        if store.name.isEmpty { store.name = u }
        UserDefaults.standard.set(remember, forKey: "nector.remember")
        withAnimation { store.loggedIn = true }
    }
}

struct RootView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        if store.loggedIn {
            ContentView().id(store.lamp)
        } else {
            LampLoginView()
        }
    }
}

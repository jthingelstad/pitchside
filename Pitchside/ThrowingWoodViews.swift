import PitchsideDesign
import PitchsideModel
import SwiftUI

// The Throwing Wood section and the account screen (1.1.0; Jamie, 2026-12-12). Signed in
// with a Throwing Wood account, every game played there is listed and opens as a score
// sheet. Throwing Wood games stay here: never in Recent games, Stats or the totals.

/// Games → Throwing Wood.
struct ThrowingWoodView: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  /// Opens a kept game's score sheet.
  let open: (UUID) -> Void
  @State private var problem: String?

  private var tw: ThrowingWoodAccountModel { model.throwingWood }

  var body: some View {
    VStack(spacing: 0) {
      ScreenHeader("Throwing Wood", back: "Games", action: { dismiss() }).clearsWindowControls()
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          accountCard
          if let account = tw.account { list(account) }
          files
          Text("Throwing Wood games stay in this section. They never count in your Stats or a player's totals.")
            .psHelp()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .refreshable {
        await tw.check()
        await tw.refresh()
      }
    }
    .background(Color.psGround)
    .toolbar(.hidden, for: .navigationBar)
    .task(id: tw.account?.id) { if tw.account != nil && !tw.loaded { await tw.refresh() } }
    .alert("Not opened", isPresented: .constant(problem != nil), presenting: problem) { _ in
      Button("OK") { problem = nil }
    } message: { Text($0) }
  }

  @ViewBuilder var accountCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      switch tw.phase {
      case .signedIn(let account):
        HStack(alignment: .firstTextBaseline) {
          VStack(alignment: .leading, spacing: 2) {
            Text(account.name ?? "Signed in").font(PSFont.display(24, relativeTo: .title2))
              .foregroundStyle(Color.psText)
            if let tag = account.tag { Text(tag).font(PSFont.body(15)).foregroundStyle(Color.psMuted) }
          }
          Spacer(minLength: 8)
          NavigationLink("Account", value: Route.account).buttonStyle(.quiet).fixedSize()
        }
      case .checking:
        HStack(spacing: 10) {
          ProgressView().accessibilityHidden(true)
          Text("Checking your account").font(PSFont.body(16)).foregroundStyle(Color.psText)
        }
      default:
        Text("Your Throwing Wood games").font(PSFont.display(24, relativeTo: .title2))
          .foregroundStyle(Color.psText)
        Text("Sign in with your Throwing Wood account to see every game you played there. Tap one to open its score sheet.")
          .font(PSFont.body(16)).foregroundStyle(Color.psText)
          .fixedSize(horizontal: false, vertical: true)
        NavigationLink(value: Route.account) { Text("Sign in") }
          .buttonStyle(.psSolid)
          .accessibilityIdentifier("throwingWoodSignIn")
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .psCard()
  }

  @ViewBuilder func list(_ account: ThrowingWoodAccount) -> some View {
    Text("Your games").psKick()
    if let why = tw.listProblem { Text(why).font(PSFont.body(15)).foregroundStyle(Color.psWarn) }
    if tw.loaded && tw.games.isEmpty {
      Text("Games you play in Throwing Wood show up here.").psHelp()
    } else if !tw.loaded && tw.loading {
      ProgressView().frame(maxWidth: .infinity)
    }
    ForEach(tw.games) { game in row(game) }
    if tw.next != nil {
      Button(tw.loading ? "Loading" : "Show 20 more") { Task { await tw.loadMore() } }
        .buttonStyle(.quiet)
        .disabled(tw.loading)
    }
  }

  @ViewBuilder func row(_ game: ThrowingWoodGame) -> some View {
    let why = tw.noSheet(game, store: model.store)
    let opening = game.tag != nil && tw.opening == game.tag
    let label = HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(game.place).font(PSFont.body(16, .bold)).foregroundStyle(Color.psText)
        Text(game.line).font(PSFont.body(15)).foregroundStyle(Color.psText)
        Text(why.map { "\(shortDay(game.at)) · \($0)" } ?? shortDay(game.at))
          .font(PSFont.body(14)).foregroundStyle(Color.psMuted)
      }
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 4)
      if opening {
        ProgressView().accessibilityLabel("Opening")
      } else if why == nil {
        Image(systemName: "chevron.right").font(.system(size: 16, weight: .bold))
          .foregroundStyle(Color.psText).accessibilityHidden(true)
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
    .psBox()
    .contentShape(Rectangle())

    let id = "tw-" + (Tag.code(game.tag) ?? "none")
    if why != nil {
      label.accessibilityElement(children: .combine).accessibilityIdentifier(id)
    } else {
      Button { openSheet(game) } label: { label }
        .buttonStyle(.plain)
        .disabled(tw.opening != nil)
        .accessibilityHint("Opens the score sheet")
        .accessibilityIdentifier(id)
    }
  }

  private func openSheet(_ game: ThrowingWoodGame) {
    Task {
      do {
        if let kept = try await model.openThrowingWood(game) { open(kept.id) }
      } catch let error as ThrowingWoodError {
        problem = error.words
      } catch {
        problem = AppModel.words(error)
      }
    }
  }

  /// Throwing Wood games on this phone that the list above does not show: files opened
  /// from the share sheet, and sheets fetched before whose game is not in the rows shown
  /// (signed out, the list failed to load, or another account's).
  @ViewBuilder var files: some View {
    let shown = Set(tw.games.compactMap { Tag.read($0.tag) })
    let kept = model.throwingWoodFiles.filter { game in
      guard let tag = Tag.read(game.throwingWoodTag) else { return true }
      return !shown.contains(tag)
    }
    if !kept.isEmpty {
      Text("On this phone").psKick()
      ForEach(kept) { game in
        let read = model.read(game)
        NavigationLink(value: Route.throwingWoodSheet(game.id)) {
          HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
              Text(resultTitle(game, read)).font(PSFont.body(16, .bold)).foregroundStyle(Color.psText)
              Text(resultDetail(game, read)).font(PSFont.body(14)).foregroundStyle(Color.psMuted)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.system(size: 16, weight: .bold))
              .foregroundStyle(Color.psText).accessibilityHidden(true)
          }
          .padding(.horizontal, 12)
          .padding(.vertical, 8)
          .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
          .psBox()
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the score sheet")
        .contextMenu { Button("Delete this game", role: .destructive) { model.delete(game) } }
      }
    }
  }
}

/// The Throwing Wood account: sign in with an emailed code, see who you are, sign out.
struct AccountView: View {
  @Environment(AppModel.self) private var model
  @State private var email = ""
  @State private var code = ""
  @FocusState private var focus: Field?
  private enum Field { case email, code }

  private var tw: ThrowingWoodAccountModel { model.throwingWood }

  var body: some View {
    PushedScreen(title: "Account", back: "Throwing Wood") {
      switch tw.phase {
      case .signedIn(let account): signedIn(account)
      case .codeSent(let address): codeStep(address)
      case .checking:
        ProgressView().frame(maxWidth: .infinity)
      case .signedOut: emailStep
      }
      if let problem = tw.problem {
        Text(problem).font(PSFont.body(16, .bold)).foregroundStyle(Color.psWarn)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("accountProblem")
      }
      Text("Pitchside only reads your Throwing Wood games. Games you score here stay on this phone.")
        .psHelp()
    }
  }

  @ViewBuilder var emailStep: some View {
    Text("Sign in with your Throwing Wood account: the same one you use to play Throwing Wood.")
      .font(PSFont.body(17)).foregroundStyle(Color.psText)
      .fixedSize(horizontal: false, vertical: true)
    Text("Email").font(PSFont.body(15, .bold)).foregroundStyle(Color.psText)
    field("you@example.com", text: $email)
      .textContentType(.emailAddress)
      .keyboardType(.emailAddress)
      .textInputAutocapitalization(.never)
      .submitLabel(.send)
      .focused($focus, equals: .email)
      .onSubmit(send)
      .accessibilityLabel("Email")
      .accessibilityIdentifier("accountEmail")
    Button(tw.busy ? "Sending" : "Send code", action: send)
      .buttonStyle(.psSolid)
      .disabled(tw.busy || !AccountInput.validEmail(email))
      .accessibilityIdentifier("sendCode")
    Text("We email you a six-digit code. No password needed.").psHelp()
  }

  @ViewBuilder func codeStep(_ address: String) -> some View {
    Text("Check your email. We sent a code to \(address).")
      .font(PSFont.body(17)).foregroundStyle(Color.psText)
      .fixedSize(horizontal: false, vertical: true)
    Text("Code").font(PSFont.body(15, .bold)).foregroundStyle(Color.psText)
    field("123456", text: $code)
      .textContentType(.oneTimeCode)
      .keyboardType(.numberPad)
      .focused($focus, equals: .code)
      .accessibilityLabel("Six-digit code")
      .accessibilityIdentifier("accountCode")
    Button(tw.busy ? "Signing in" : "Sign in") { Task { await tw.verify(code: code) } }
      .buttonStyle(.psSolid)
      .disabled(tw.busy || !AccountInput.validCode(code))
      .accessibilityIdentifier("verifyCode")
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) { codeActions(address).fixedSize(horizontal: true, vertical: false) }
      VStack(spacing: 8) { codeActions(address) }
    }
    .onAppear { focus = .code }
  }

  @ViewBuilder func codeActions(_ address: String) -> some View {
    Button("Send a new code") {
      code = ""
      Task { await tw.sendCode(to: address) }
    }
    .buttonStyle(.quiet).disabled(tw.busy)
    Button("Use another email") {
      code = ""
      tw.startOver()
    }
    .buttonStyle(.quiet).disabled(tw.busy)
  }

  @ViewBuilder func signedIn(_ account: ThrowingWoodAccount) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("You're in!").psKick()
      Text(account.name ?? "No player name yet").font(PSFont.display(28, relativeTo: .title))
        .foregroundStyle(Color.psText)
      if let tag = account.tag { Text(tag).font(PSFont.body(16, .bold)).foregroundStyle(Color.psMuted) }
      Text(account.email).font(PSFont.body(15)).foregroundStyle(Color.psMuted)
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .psCard()
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("accountCard")
    Text("This is your Throwing Wood account. Your Throwing Wood games are under Games › Throwing Wood. Signing in here does not sign you out of the Throwing Wood app.")
      .font(PSFont.body(16)).foregroundStyle(Color.psText)
      .fixedSize(horizontal: false, vertical: true)
    Button(tw.busy ? "Signing out" : "Sign out") { Task { await tw.signOut() } }
      .buttonStyle(.ps)
      .disabled(tw.busy)
      .accessibilityIdentifier("signOut")
  }

  private func send() {
    guard AccountInput.validEmail(email), !tw.busy else { return }
    Task {
      await tw.sendCode(to: email)
      if case .codeSent = tw.phase { focus = .code }
    }
  }

  private func field(_ prompt: String, text: Binding<String>) -> some View {
    TextField(prompt, text: text)
      .font(PSFont.body(18))
      .autocorrectionDisabled()
      .padding(.horizontal, 12)
      .frame(minHeight: 52)
      .background(Color.psField, in: RoundedRectangle(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.psLine, lineWidth: 1))
  }
}

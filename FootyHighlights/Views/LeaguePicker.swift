import FootyKit
import SwiftUI

enum BzzoiroKeyText {
    static func usedFor(_ leagues: String) -> String {
        "Used for: \(leagues). They stay off without it. Adds their fixtures, round numbers, "
            + "matches without highlights and league tables."
    }
}

/// Asks for the Bzzoiro key when a league that needs it is turned on. Cancel leaves those leagues off.
struct BzzoiroKeyPrompt: View {
    /// The leagues being turned on.
    let leagueIds: Set<String>
    /// What Save does with the key. Default: store it, turn the leagues on and fetch them.
    var save: ((AppModel, String) async -> Void)?
    var onCancel: () -> Void = {}
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(names) \(leagueIds.count == 1 ? "needs" : "need") a free key").font(.title2.weight(.semibold))
            Text(
                "Fixtures, results and tables for \(names) come from Bzzoiro Sports Data, which needs your own "
                    + "free key. Without it \(leagueIds.count == 1 ? "this league stays" : "these leagues stay") off."
            )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            SecureField("Paste your Bzzoiro token", text: $key).textFieldStyle(.roundedBorder)
            Link("Register for a free key", destination: Formatting.bzzoiroKeyURL).font(.callout)
            HStack {
                Spacer()
                Button("Cancel") {
                    onCancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save and turn on") {
                    saving = true
                    Task {
                        if let save {
                            await save(model, key)
                        } else {
                            await model.saveBzzoiroKey(key, enabling: leagueIds)
                        }
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || saving)
            }
        }
        .padding(24)
        .frame(width: 440)
    }

    private var names: String {
        Formatting.list(model.config.competitionsByPriority.filter { leagueIds.contains($0.id) }.map(\.name))
    }
}

/// Identifiable wrapper so a set of league IDs can drive `.sheet(item:)`.
struct PendingKeyLeagues: Identifiable {
    let ids: Set<String>
    var id: String { ids.sorted().joined(separator: ",") }
}

/// On/off toggle for every supported league, in priority order. Changes apply immediately.
struct LeagueToggleList: View {
    @Environment(AppModel.self) private var model
    @State private var pendingKey: PendingKeyLeagues?

    var body: some View {
        ForEach(model.config.competitionsByPriority) { competition in
            Toggle(
                isOn: Binding(
                    get: { model.isEnabled(competition.id) },
                    set: { on in
                        if on, model.needsMissingKey(competition.id) {
                            pendingKey = PendingKeyLeagues(ids: [competition.id])
                        } else {
                            model.setLeague(competition.id, enabled: on)
                        }
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(competition.name)
                    Text(sourceNote(competition)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(item: $pendingKey) { pending in BzzoiroKeyPrompt(leagueIds: pending.ids).environment(model) }
    }

    private func sourceNote(_ competition: CompetitionConfig) -> String {
        let channels = model.sources(for: competition).compactMap { model.config.channels[$0]?.name }
        let note = "Highlights from " + channels.joined(separator: ", then ")
        return model.needsMissingKey(competition.id) ? note + ". Needs a Bzzoiro key." : note
    }
}

/// "Add/remove leagues" sheet from the home page.
struct LeaguePickerSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Add or remove leagues").font(.title2.weight(.semibold)).padding(20)
            Form { LeagueToggleList() }
                .formStyle(.grouped)
            HStack {
                Text("Turned-off leagues are hidden and not downloaded.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 460, height: 520)
    }
}

/// First launch: choose leagues before seeing the home page.
struct FirstLeagueChoiceSheet: View {
    @Environment(AppModel.self) private var model
    @State private var chosen: Set<String> = []
    @State private var pendingKey: PendingKeyLeagues?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Which leagues do you follow?").font(.title2.weight(.semibold))
                Text("Only these appear on your home page and get downloaded. You can change this any time.")
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            Form {
                ForEach(model.config.competitionsByPriority) { competition in
                    Toggle(
                        model.needsMissingKey(competition.id)
                            ? "\(competition.name) (needs a Bzzoiro key)" : competition.name,
                        isOn: Binding(
                            get: { chosen.contains(competition.id) },
                            set: { on in
                                if on { chosen.insert(competition.id) } else { chosen.remove(competition.id) }
                            }))
                }
            }
            .formStyle(.grouped)
            HStack {
                Button(chosen.count == model.config.competitions.count ? "Select none" : "Select all") {
                    chosen =
                        chosen.count == model.config.competitions.count ? [] : Set(model.config.competitions.map(\.id))
                }
                Spacer()
                Button("Continue") { finish() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
            }
            .padding(20)
        }
        .frame(width: 460, height: 520)
        .interactiveDismissDisabled()
        .sheet(item: $pendingKey) { pending in
            // Cancel continues without the leagues that need the key; Save turns them on with the rest.
            BzzoiroKeyPrompt(
                leagueIds: pending.ids,
                save: { model, key in
                    model.storeKey(.bzzoiro, value: key)
                    model.setLeagues(chosen)
                },
                onCancel: {
                    // Without the key those leagues stay off; if nothing else was chosen, stay on this screen.
                    let rest = chosen.subtracting(pending.ids)
                    if rest.isEmpty { chosen = rest } else { model.setLeagues(rest) }
                }
            )
            .environment(model)
        }
    }

    private func finish() {
        let needKey = Set(chosen.filter(model.needsMissingKey))
        if needKey.isEmpty {
            model.setLeagues(chosen)
        } else {
            pendingKey = PendingKeyLeagues(ids: needKey)
        }
    }
}

/// Settings → Leagues.
struct LeagueSettings: View {
    var body: some View {
        Form {
            Section {
                LeagueToggleList()
            } footer: {
                Text("Turned-off leagues are hidden from the home page and not downloaded, which saves API quota.")
            }
            LaunchLeagueSettings()
            SourceOrderSettings()
        }
        .formStyle(.grouped)
    }
}

/// Settings → Leagues: which leagues are checked for new highlights when the app opens (up to ten).
struct LaunchLeagueSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let chosen = model.launchLeagues
        Section {
            ForEach(model.followedLeagues) { competition in
                Toggle(
                    competition.name,
                    isOn: Binding(
                        get: { chosen.contains(competition.id) },
                        set: { model.setLaunchLeague(competition.id, $0) })
                )
                .disabled(!chosen.contains(competition.id) && chosen.count >= AppModel.maxLaunchLeagues)
            }
        } header: {
            Text("Check for updates on launch")
        } footer: {
            Text(
                "Up to \(AppModel.maxLaunchLeagues) leagues (\(chosen.count) chosen). The others update when you press "
                    + "Refresh or their own refresh button. A league updated in the last 15 minutes isn't checked again.")
        }
    }
}

/// Settings → Leagues: for leagues with more than one in-app source, which to use first and whether to fall back.
struct SourceOrderSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ForEach(model.config.competitionsByPriority.filter { !$0.sourceOrderOptions.isEmpty }) { competition in
            Section {
                Picker(
                    "Highlights from",
                    selection: Binding(
                        get: { model.sources(for: competition) },
                        set: { model.setSources($0, for: competition) })
                ) {
                    ForEach(competition.sourceOrderOptions, id: \.self) { order in
                        Text(label(order)).tag(order)
                    }
                }
                ForEach(competition.playableChannels, id: \.self) { key in
                    if let channel = model.config.channels[key] {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channel.name).font(.callout.weight(.medium))
                            Text(channel.sourceNote ?? "").font(.caption).foregroundStyle(.secondary)
                        }
                        .opacity(unavailable(channel) ? 0.5 : 1)
                    }
                }
                if competition.playableChannels.contains(where: { model.config.channels[$0].map(unavailable) ?? false })
                {
                    Text("Add a football-data.org key in the API Keys tab to use the sources that need it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("\(competition.name) highlight sources")
            } footer: {
                Text("The first source is used where it has the match; the second fills in the matches it misses.")
            }
        }
    }

    private func label(_ order: [String]) -> String {
        let names = order.compactMap { model.config.channels[$0]?.name }
        return names.count == 1 ? "\(names[0]) only" : names.joined(separator: ", then ")
    }

    /// Needs fixture data the viewer hasn't set up.
    private func unavailable(_ channel: ChannelConfig) -> Bool {
        channel.needsFixtureData && !model.hasFootballDataKey
    }
}

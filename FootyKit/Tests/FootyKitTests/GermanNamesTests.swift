import Testing

@testable import FootyKit

struct GermanNamesTests {
    let names = GermanNames.bundled()

    @Test func teamsAndCountries() {
        #expect(names.english("Deutschland") == "Germany")
        #expect(names.english("AC Mailand") == "AC Milan")
        #expect(names.english("SSC Neapel") == "Napoli")
    }

    @Test func roundNames() {
        #expect(names.english("3. Spieltag") == "Matchday 3")
        #expect(names.english("Gruppe B") == "Group B")
        #expect(names.english("Viertelfinale Hinspiele") == "Quarter-finals · 1st leg")
        #expect(names.english("Achtelfinale Rückspiele") == "Round of 16 · 2nd leg")
        #expect(names.english("Finale") == "Final")
    }

    @Test func unknownNamesStayGerman() {
        #expect(names.english("Aston Villa") == "Aston Villa")
        #expect(names.english("Kickers Offenbach") == "Kickers Offenbach")
    }
}

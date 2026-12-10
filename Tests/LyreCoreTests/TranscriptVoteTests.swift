import Testing
@testable import LyreCore

@Suite struct TranscriptVoteTests {
    @Test func primaryStandsWithoutMajority() {
        let p = "Okay, is this table ready to ship?"
        #expect(TranscriptVote.vote([p, "okay is this cable ready to ship", "okay is the table ready to ship"]) == p)
        // Fewer than three transcripts: nothing to vote.
        #expect(TranscriptVote.vote([p, "something else"]) == p)
    }

    @Test func majorityReplacesWordKeepingPunctuation() {
        let v = TranscriptVote.vote(["Also, sorry, the cat didn't move.", "Also sorry the hat didn't move.", "also sorry, the hat didn't move"])
        #expect(v == "Also, sorry, the hat didn't move.")
        // Replacing the last word of a sentence keeps the primary's period.
        #expect(TranscriptVote.vote(["Press enter to choose Fren.", "Press enter to choose French.", "press enter to choose french"])
            == "Press enter to choose French.")
    }

    @Test func positionalCapitalIsNotCopied() {
        #expect(TranscriptVote.vote(["I said settings page here.", "I said. The settings page here.", "i said the settings page here"])
            == "I said the settings page here.")
    }

    @Test func majorityInsertsAndDrops() {
        // Inserted at the end: the primary's period moves after the run.
        #expect(TranscriptVote.vote(["Close the door.", "Close the door again.", "close the door again"]) == "Close the door again.")
        #expect(TranscriptVote.vote(["I can fix it.", "I think I can fix it.", "I think I can fix it"]) == "I think I can fix it.")
        // A word only the primary heard is dropped next to a replaced word; its punctuation stays.
        #expect(TranscriptVote.vote(["Check note book.", "Check Notebook.", "check notebook"]) == "Check Notebook.")
        // Alone, it stays: the others more likely clipped it.
        #expect(TranscriptVote.vote(["I've got a plan going.", "a plan going.", "A plan going"]) == "I've got a plan going.")
        #expect(TranscriptVote.vote(["Wash them and put them away.", "Wash them put them away.", "wash them put them away"]) == "Wash them and put them away.")
    }

    @Test func emptyPrimary() {
        #expect(TranscriptVote.vote(["", "Thank you.", "thank you"]) == "Thank you.")
        #expect(TranscriptVote.vote(["", "", "Thank you."]) == "")
    }

    @Test func isPrimaryDecidedExactThresholds() {
        // Fewer than 3 maximum possible transcripts: primary always stands, even if non-canonical.
        #expect(TranscriptVote.isPrimaryDecided(primary: "Hello, world.", voters: [], pending: 0))
        #expect(TranscriptVote.isPrimaryDecided(primary: "Hello, world.", voters: [], pending: 1))
        #expect(TranscriptVote.isPrimaryDecided(primary: "  Hello   world.  ", voters: [], pending: 1))
        #expect(TranscriptVote.isPrimaryDecided(primary: "...", voters: ["something"], pending: 0))

        // 3 total: primary + 1 agreeing voter is unassailable regardless of the 3rd voter.
        #expect(TranscriptVote.isPrimaryDecided(primary: "Hello, world.", voters: ["hello world"], pending: 1))
        #expect(TranscriptVote.isPrimaryDecided(primary: "Didn\u{2019}t stop!", voters: ["  didn't   stop  "], pending: 1))
        #expect(TranscriptVote.isPrimaryDecided(primary: "", voters: [""], pending: 1))
        #expect(TranscriptVote.isPrimaryDecided(primary: "", voters: ["..."], pending: 1))

        // 3 total: disagreeing voter leaves the 3rd voter able to swing the majority.
        #expect(!TranscriptVote.isPrimaryDecided(primary: "the cat", voters: ["the hat"], pending: 1))
        #expect(!TranscriptVote.isPrimaryDecided(primary: "the cat", voters: ["the cat ran"], pending: 1))
        #expect(!TranscriptVote.isPrimaryDecided(primary: "the cat", voters: ["cat"], pending: 1))
        #expect(!TranscriptVote.isPrimaryDecided(primary: "the cat", voters: [""], pending: 1))
        #expect(!TranscriptVote.isPrimaryDecided(primary: "", voters: ["thank you"], pending: 1))

        // Non-canonical primary formatting: 2-way fallback keeps raw primary while 3-way vote
        // normalizes whitespace and strips punctuation-only tokens, so wait for the 3rd voter.
        let nonCanonical = ["  Hello world.", "Hello world.  ", "Hello   world.", "Wait — what?", "...", "   "]
        for p in nonCanonical {
            let v2 = p.split(whereSeparator: \.isWhitespace).filter { $0 != "—" && $0 != "..." }.joined(separator: " ").lowercased()
            #expect(!TranscriptVote.isPrimaryDecided(primary: p, voters: [v2], pending: 1))
            // Confirm why: 3-way vote actually differs from raw primary here.
            #expect(TranscriptVote.vote([p, "unrelated text", v2]) != p)
        }

        // General N-voter majority thresholds: agreeing * 2 >= maxTotal.
        #expect(TranscriptVote.isPrimaryDecided(primary: "alpha beta", voters: ["ALPHA BETA"], pending: 2))   // 2 of 4 -> need 3
        #expect(!TranscriptVote.isPrimaryDecided(primary: "alpha beta", voters: ["ALPHA BETA"], pending: 3))  // 2 of 5 -> need 3
        #expect(TranscriptVote.isPrimaryDecided(primary: "alpha beta", voters: ["alpha beta", "Alpha, beta."], pending: 2)) // 3 of 5
        #expect(TranscriptVote.isPrimaryDecided(primary: "alpha beta", voters: ["alpha beta", "alpha beta"], pending: 3))   // 3 of 6 -> need 4
        #expect(!TranscriptVote.isPrimaryDecided(primary: "alpha beta", voters: ["alpha beta", "alpha beta"], pending: 4))  // 3 of 7 -> need 4
    }

    @Test func earlyExitInvariantAcrossAdversarialThirdVoters() {
        let agreeingPairs: [(primary: String, voter: String)] = [
            ("", ""),
            ("", "..."),
            ("", "   ---  "),
            ("Yes.", "yes"),
            ("Hello, world!", "hello world"),
            ("Also, sorry, the cat didn\u{2019}t move.", "also sorry the cat didn't move"),
            ("Wait—what happened in 2026?", "wait—what happened in 2026"),
            ("Check $42.50 at 3:15 PM.", "check 42.50 at 3:15 pm"),
            ("One, two, three, four, five.", "  ONE   two...  three!! four five  "),
            ("Dr. Smith's lab-tested API.", "dr smith's lab-tested api"),
        ]

        let adversarial: [String] = [
            "",
            "   ",
            "...",
            "—",
            "completely different words altogether here now",
            "HELLO WORLD",
            "yes yes yes yes yes",
            "Extra prefix words before Hello, world!",
            "Hello, world! Extra suffix words after.",
            "Hello, inserted middle words world!",
            "Also, sorry, the hat didn't move.",
            "Also sorry the cat moved.",
            "Check note book.",
            "One two three.",
            "One two three four five six seven eight.",
            "the",
            "a b c d e f g h i j k l m n o p",
            "Hello, world? Wait. Really!",
            "didn't didn't didn't",
            "2026 2026 2026",
        ]

        for (primary, voter) in agreeingPairs {
            #expect(TranscriptVote.isPrimaryDecided(primary: primary, voters: [voter], pending: 1))
            // 2-transcript fallback matches primary.
            #expect(TranscriptVote.vote([primary, voter]) == primary)
            // Every adversarial 3rd voter in either position leaves vote equal to primary.
            for third in adversarial {
                #expect(TranscriptVote.vote([primary, third, voter]) == primary)
                #expect(TranscriptVote.vote([primary, voter, third]) == primary)
            }
            // 4-voter case (2 agreeing, 2 adversarial pending): still invariant even if both
            // remaining voters emit the exact same adversarial transcript.
            #expect(TranscriptVote.isPrimaryDecided(primary: primary, voters: [voter], pending: 2))
            for third in adversarial {
                #expect(TranscriptVote.vote([primary, third, voter, third]) == primary)
                #expect(TranscriptVote.vote([primary, third, third, voter]) == primary)
            }
        }
    }

    @Test("isPrimaryDecided handles Int.max pending without overflowing")
    func isPrimaryDecidedHandlesIntMaxPending() {
        #expect(!TranscriptVote.isPrimaryDecided(primary: "hello world", voters: ["hello world"], pending: Int.max))
        #expect(!TranscriptVote.isPrimaryDecided(primary: "hello world", voters: [], pending: Int.max - 1))
    }
}

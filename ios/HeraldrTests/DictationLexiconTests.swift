import Foundation
import Testing

@testable import Heraldr

@Suite("Dictation lexicon")
struct DictationLexiconTests {
    private func dictated(_ text: String) -> ComposeView.Origin {
        .dictated(DictatedText(.cleaned(text, raw: text)))
    }

    private func summary(_ lexicon: DictationLexicon) -> [String] {
        lexicon.terms.map { term in ([term.text] + term.variants.map(\.heard)).joined(separator: " ← ") }
    }

    private func temporaryStore() throws -> DictationLexiconStore {
        let directory = FileManager.default.temporaryDirectory.appending(path: "lexicon-\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: "dictation-lexicon-\(UUID())"))
        return DictationLexiconStore(fileURL: directory.appending(path: "dictation-lexicon.json"), defaults: defaults)
    }

    @Test("a short substitution fixed in the preview becomes a term with what was heard")
    func shortSubstitutionIsLearned() {
        var lexicon = DictationLexicon()

        lexicon.learn(
            sent: "Then git push the branch to origin.",
            origin: dictated("Then on push the branch to origin."))

        #expect(summary(lexicon) == ["git push ← on push"])
        #expect(lexicon.terms.first?.source == .learned)
        #expect(lexicon.vocabulary == ["git push"])
    }

    @Test("a long rewrite of the text is not learned")
    func longRewriteIsNotLearned() {
        var lexicon = DictationLexicon()

        lexicon.learn(
            sent: "Fix the crash at launch when the Mac is unreachable.",
            origin: dictated("So actually we should look into why the app crashes when you start it offline."))

        #expect(lexicon.terms.isEmpty)
    }

    @Test("a replacement of more than three words is not learned, even in a barely edited text")
    func longSubstitutionIsNotLearned() {
        var lexicon = DictationLexicon()

        lexicon.learn(
            sent: "Look at the dispatch.sh file in the mac folder of the heraldr project and tell me what is wrong.",
            origin: dictated("Look at the this patch dot s h file in the mac folder of the heraldr project and tell me what is wrong."))

        #expect(lexicon.terms.isEmpty)
    }

    @Test("a written or pasted send teaches nothing")
    func writtenOrPastedSendsTeachNothing() {
        var lexicon = DictationLexicon()

        lexicon.learn(sent: "Then git push the branch.", origin: .written)
        lexicon.learn(sent: "Then git push the branch.", origin: .pasted)

        #expect(lexicon.terms.isEmpty)
    }

    @Test("a dictation sent as is, or only touched up in case and punctuation, teaches nothing")
    func untouchedDictationTeachesNothing() {
        var lexicon = DictationLexicon()

        lexicon.learn(sent: "then, on push the branch", origin: dictated("Then on push the branch."))

        #expect(lexicon.terms.isEmpty)
    }

    @Test("the same mistake fixed again moves to the top without duplicate")
    func repeatedCorrectionIsNotDuplicated() {
        var lexicon = DictationLexicon()
        lexicon.learn(sent: "Then git push the branch.", origin: dictated("Then on push the branch."))
        lexicon.learn(sent: "Open the GitHub file tomorrow.", origin: dictated("Open the guide hub file tomorrow."))

        lexicon.learn(sent: "Then git push to main.", origin: dictated("Then on push to main."))

        #expect(summary(lexicon) == ["git push ← on push", "GitHub ← guide hub"])
        #expect(lexicon.terms.first?.variants.first?.count == 2)
    }

    @Test("another mistake for a known term joins its variants")
    func newVariantJoinsKnownTerm() {
        var lexicon = DictationLexicon()
        lexicon.learn(sent: "Open the Acme dashboard tomorrow morning.", origin: dictated("Open the ack me dashboard tomorrow morning."))

        lexicon.learn(sent: "Restart acme tonight please.", origin: dictated("Restart ac me tonight please."))

        #expect(summary(lexicon) == ["Acme ← ac me ← ack me"])
    }

    @Test("undoing in the preview a replacement made by the code forgets the variant, without learning the reverse")
    func revertedReplacementForgetsVariant() {
        var lexicon = DictationLexicon()
        lexicon.define("Acme", heard: ["ack me", "ac me"])

        lexicon.learn(
            sent: "Open the ack me dashboard tomorrow morning.",
            origin: dictated("Open the Acme dashboard tomorrow morning."))

        #expect(summary(lexicon) == ["Acme ← ac me"])
    }

    @Test("undoing a single-word replacement also forgets the variant, despite the neighbouring word kept")
    func revertedSingleWordReplacementForgetsVariant() {
        var lexicon = DictationLexicon()
        lexicon.define("GitHub", heard: ["guithub", "guide hub"])

        lexicon.learn(
            sent: "Open the guithub tomorrow morning.",
            origin: dictated("Open the GitHub tomorrow morning."))

        #expect(summary(lexicon) == ["GitHub ← guide hub"])
    }

    @Test("undoing the same replacement twice in one send forgets the variant, without learning the reverse")
    func replacementRevertedTwiceForgetsVariant() {
        var lexicon = DictationLexicon()
        lexicon.define("GitHub", heard: ["guithub"])

        lexicon.learn(
            sent: "Open guithub tomorrow and check guithub today",
            origin: dictated("Open GitHub tomorrow and check GitHub today"))

        #expect(summary(lexicon) == ["GitHub"])
    }

    @Test("undoing the same replacement in two dictation bursts forgets the variant, without learning the reverse")
    func replacementRevertedInTwoSalvesForgetsVariant() {
        var lexicon = DictationLexicon()
        lexicon.define("GitHub", heard: ["guithub"])
        let first = DictatedText(.cleaned("Open GitHub tomorrow morning.", raw: "Open guithub tomorrow morning."))
        let second = first.appending(
            .cleaned("Then check GitHub today.", raw: "Then check guithub today."),
            after: "Open guithub tomorrow morning.")

        lexicon.learn(
            sent: "Open guithub tomorrow morning.\nThen check guithub today.",
            origin: .dictated(second))

        #expect(summary(lexicon) == ["GitHub"])
    }

    @Test("undoing a replacement that shares a word with its term forgets the variant, without learning the reverse")
    func revertedReplacementSharingAWordForgetsVariant() {
        var lexicon = DictationLexicon()
        lexicon.define("git stash", heard: ["git cash"])

        lexicon.learn(sent: "Run git cash today", origin: dictated("Run git stash today"))

        #expect(summary(lexicon) == ["git stash"])
    }

    @Test("a correction right next to an undone replacement is still learned")
    func correctionNextToRevertedReplacementIsLearned() {
        var lexicon = DictationLexicon()
        lexicon.define("GitHub", heard: ["guithub"])

        lexicon.learn(
            sent: "Open the invoices guithub today",
            origin: dictated("Open the invoice GitHub today"))

        #expect(summary(lexicon) == ["invoices GitHub ← invoice GitHub", "GitHub"])
    }

    @Test("a correction taken back after the next dictation burst teaches nothing, in either direction")
    func correctionTakenBackTeachesNothing() {
        var lexicon = DictationLexicon()
        let first = DictatedText(.cleaned("Then git cash the changes.", raw: "Then git cash the changes."))
        let second = first.appending(
            .cleaned("Then open the pull request.", raw: "Then open the pull request."),
            after: "Then git stash the changes.")

        lexicon.learn(
            sent: "Then git cash the changes.\nThen open the pull request.",
            origin: .dictated(second))

        #expect(lexicon.terms.isEmpty)
    }

    @Test("a rewrite that happens to contain a variant forgets nothing")
    func rewriteContainingAVariantForgetsNothing() {
        var lexicon = DictationLexicon()
        lexicon.define("git push", heard: ["on push"])

        lexicon.learn(
            sent: "Explain what the workflow does on push",
            origin: dictated("Commit everything then git push"))

        #expect(summary(lexicon) == ["git push ← on push"])
    }

    @Test("a term sent untouched keeps the variant it contains")
    func untouchedTermKeepsVariantItContains() {
        var lexicon = DictationLexicon()
        lexicon.define("GitHub Actions", heard: ["GitHub"])

        lexicon.learn(
            sent: "Check the GitHub Actions logs for errors",
            origin: dictated("Check the GitHub Actions logs for errors"))

        #expect(summary(lexicon) == ["GitHub Actions ← GitHub"])
    }

    @Test("a correction next to a term is learned even when both together read like a variant of the term")
    func correctionReadingLikeAVariantIsLearned() {
        var lexicon = DictationLexicon()
        lexicon.define("GitHub", heard: ["GitHub Actions"])

        lexicon.learn(
            sent: "Check the GitHub Actions logs for errors",
            origin: dictated("Check the GitHub auctions logs for errors"))

        #expect(summary(lexicon) == ["Actions logs ← auctions logs", "GitHub ← GitHub Actions"])
    }

    @Test("deleting a sentence with a term, next to one with its variant, teaches and forgets nothing")
    func deletedSentenceIsNotAnUndoneReplacement() {
        var lexicon = DictationLexicon()
        lexicon.define("Amazon Web Services", heard: ["AWS"])
        let dictated = DictatedText(
            .cleaned("Update the tests.", raw: "Update the tests."),
            after: "Remove Amazon Web Services. Keep AWS in the list of allowed labels.")

        lexicon.learn(
            sent: "Keep AWS in the list of allowed labels.\nUpdate the tests.",
            origin: .dictated(dictated))

        #expect(summary(lexicon) == ["Amazon Web Services ← AWS"])
    }

    @Test("two undone replacements sharing a word both forget their variant")
    func overlappingRevertedReplacementsForgetTheirVariants() {
        var lexicon = DictationLexicon()
        lexicon.define("the billing", heard: ["our billing"])
        lexicon.define("billing service", heard: ["billing server"])

        lexicon.learn(
            sent: "Check our billing server logs for errors",
            origin: dictated("Check the billing service logs for errors"))

        #expect(summary(lexicon) == ["billing service", "the billing"])
    }

    @Test("a correction taken back teaches nothing, even when what was heard was also corrected into another term")
    func correctionTakenBackAfterItsVariantMovedTeachesNothing() {
        var lexicon = DictationLexicon()
        let proposed = "Compare the main branch with the main branch before deploying."
        let first = DictatedText(.cleaned(proposed, raw: proposed))
        let second = first.appending(
            .cleaned("Run all checks.", raw: "Run all checks."),
            after: "Compare the master branch with the release branch before deploying.")

        lexicon.learn(
            sent: "Compare the main branch with the release branch before deploying.\nRun all checks.",
            origin: .dictated(second))

        #expect(summary(lexicon) == ["release branch ← main branch"])
    }

    @Test("a term keeps its spelling when its last variant is undone and another one learned in the same send")
    func termKeepsSpellingWhenItsVariantsChange() {
        var lexicon = DictationLexicon()
        lexicon.learn(sent: "Open the GitHub file tomorrow.", origin: dictated("Open the git hub file tomorrow."))

        lexicon.learn(
            sent: "Use github in the title and git hub in the example",
            origin: dictated("Use guide hub in the title and GitHub in the example"))

        #expect(summary(lexicon) == ["GitHub ← guide hub"])
    }

    @Test("a replacement undone in one sentence and corrected again in another is still learned")
    func correctionOfAnUndoneReplacementElsewhereIsLearned() {
        var lexicon = DictationLexicon()
        let second = DictatedText(.cleaned("Keep git hub in the example.", raw: "Keep git hub in the example."))
            .appending(.cleaned("Use git hub in the title.", raw: "Use git hub in the title."), after: "Keep GitHub in the example.")

        lexicon.learn(sent: "Keep git hub in the example.\nUse GitHub in the title.", origin: .dictated(second))

        #expect(summary(lexicon) == ["GitHub ← git hub"])
        #expect(lexicon.terms.first?.variants.first?.count == 1)
    }

    @Test("with 200 terms, one learned while another loses its last variant pushes nothing out")
    func undoneTermLeavesRoomForTheLearnedOne() {
        var lexicon = DictationLexicon()
        for index in 1...199 {
            lexicon.learn(sent: "run term\(index) now", origin: dictated("run error\(index) now"))
        }
        lexicon.learn(sent: "Open the Acme dashboard tomorrow.", origin: dictated("Open the ack me dashboard tomorrow."))

        lexicon.learn(
            sent: "Open ack me and check the git push workflow today.",
            origin: dictated("Open Acme and check the on push workflow today."))

        #expect(lexicon.terms.count == 200)
        #expect(lexicon.terms.first?.text == "git push")
        #expect(lexicon.terms.last?.text == "term1 now")
    }

    @Test("two words swapped in a burst teach nothing, a correction of one of them in the next burst is learned")
    func correctionAfterSwappedWordsIsLearned() {
        var lexicon = DictationLexicon()
        let proposed = "Merge the main branch into the release branch before deploying."
        let swapped = "Merge the release branch into the main branch before deploying."
        let second = DictatedText(.cleaned(proposed, raw: proposed))
            .appending(.cleaned("Then delete the main branch locally.", raw: "Then delete the main branch locally."), after: swapped)

        lexicon.learn(sent: swapped + "\nThen delete the release branch locally.", origin: .dictated(second))

        #expect(summary(lexicon) == ["release branch ← main branch"])
    }

    @Test("undoing a replacement next to a repeated word and a moved one is read without error")
    func undoneReplacementNextToMovedWords() {
        var lexicon = DictationLexicon()
        lexicon.define("push notification", heard: ["service notification"])
        lexicon.define("notification service", heard: ["service"])

        lexicon.learn(
            sent: "Check git push. Service notification logs are missing.",
            origin: dictated("Check git push. Push notification service logs are missing."))

        #expect(summary(lexicon) == ["notification service ← service", "push notification"])
    }

    @Test("a correction of a word repeated right after a term is learned and leaves the term alone")
    func correctionOfARepeatedWordIsLearned() {
        var lexicon = DictationLexicon()
        lexicon.define("git push", heard: ["git"])

        lexicon.learn(
            sent: "Run git push. Publish the image to staging.",
            origin: dictated("Run git push. Push the image to staging."))

        #expect(summary(lexicon) == ["Publish the ← Push the", "git push ← git"])
    }

    @Test("an undone replacement too entangled to be seen never teaches the reverse")
    func entangledUndoNeverTeachesTheReverse() {
        var lexicon = DictationLexicon()
        lexicon.define("pull request", heard: ["PR"])

        lexicon.learn(
            sent: "Check the PR. Request PR template changes from the team.",
            origin: dictated("Check the pull request template. Request pull request template changes from the team."))

        #expect(lexicon.terms.map(\.text) == ["pull request"])
    }

    @Test("an undo hidden by the last word of the term repeated right after it never teaches the reverse")
    func undoBeforeARepeatedWordNeverTeachesTheReverse() {
        var lexicon = DictationLexicon()
        lexicon.define("pull request", heard: ["PR"])

        lexicon.learn(
            sent: "Open the PR. Request a review from the team.",
            origin: dictated("Open the pull request. Request a review from the team."))

        #expect(summary(lexicon) == ["pull request ← PR"])
    }

    @Test("beyond 200 terms, the least recent ones are forgotten")
    func oldestTermsAreForgotten() {
        var lexicon = DictationLexicon()
        for index in 1...205 {
            lexicon.learn(sent: "run term\(index) now", origin: dictated("run error\(index) now"))
        }

        #expect(lexicon.terms.count == 200)
        #expect(lexicon.terms.first?.text == "term205 now")
        #expect(lexicon.terms.last?.text == "term6 now")
    }

    @Test("a correction typed between two dictation bursts is learned on send, only once")
    func correctionBetweenSalvesIsLearnedOnce() {
        var lexicon = DictationLexicon()
        let first = DictatedText(.cleaned("Then on push the branch.", raw: "Then on push the branch."))
        let second = first.appending(
            .cleaned("Then open the pull request.", raw: "Then open the pull request."),
            after: "Then git push the branch.")

        lexicon.learn(sent: second.text, origin: .dictated(second))

        #expect(summary(lexicon) == ["git push ← on push"])
        #expect(lexicon.terms.first?.variants.first?.count == 1)
    }

    @Test("text written before a dictation burst is not taken for a correction")
    func textWrittenBeforeSalveIsNotACorrection() {
        var lexicon = DictationLexicon()
        let dictated = DictatedText(
            .cleaned("Then on push the branch.", raw: "Then on push the branch."),
            after: "Fix the sign-in bug on the login page.")

        lexicon.learn(
            sent: "Fix the sign-in bug on the login page.\nThen git push the branch.",
            origin: .dictated(dictated))

        #expect(summary(lexicon) == ["git push ← on push"])
    }

    @Test("the lexicon survives an app relaunch")
    func lexiconSurvivesRelaunch() throws {
        let store = try temporaryStore()
        var lexicon = DictationLexicon()
        lexicon.learn(
            sent: "Then git push the branch.", origin: dictated("Then on push the branch."),
            at: Date(timeIntervalSince1970: 1_760_000_000))
        lexicon.define("Acme", heard: ["ack me"], at: Date(timeIntervalSince1970: 1_760_000_100))

        store.save(lexicon)

        #expect(store.load() == lexicon)
    }

    @Test("corrections from the old lexicon become terms with their variants, only once")
    func legacyCorrectionsAreMigrated() throws {
        let store = try temporaryStore()
        store.defaults.set(
            Data(
                """
                {"corrections":[
                  {"heard":"ac me","meant":"Acme","count":1,"learnedAt":781000300},
                  {"heard":"on push","meant":"git push","count":3,"learnedAt":781000200},
                  {"heard":"ack me","meant":"acme","count":2,"learnedAt":781000100}
                ]}
                """.utf8), forKey: "dictation-lexicon")

        let migrated = store.load()

        #expect(summary(migrated) == ["Acme ← ac me ← ack me", "git push ← on push"])
        #expect(migrated.terms.flatMap(\.variants).map(\.count) == [1, 2, 3])
        #expect(migrated.terms.allSatisfy { $0.source == .learned })
        #expect(store.defaults.data(forKey: "dictation-lexicon") == nil)
        #expect(store.load() == migrated)
    }

    @Test("a hand-typed term keeps its variants and takes those of another term")
    func typedTermClaimsVariants() {
        var lexicon = DictationLexicon()
        lexicon.learn(sent: "Open the GitHub file tomorrow.", origin: dictated("Open the guide hub file tomorrow."))
        lexicon.learn(sent: "Then git push the branch.", origin: dictated("Then on push the branch."))

        let accepted = lexicon.define("Git Hub", heard: ["  guide hub ", "", "guide hope"])

        #expect(accepted)
        #expect(summary(lexicon) == ["Git Hub ← guide hub ← guide hope", "git push ← on push"])
        #expect(lexicon.terms.first?.source == .typed)
        #expect(lexicon.terms.first?.variants.map(\.source) == [.typed, .typed])
    }

    @Test("editing a term removes the erased variants and keeps the origin of the remaining ones")
    func editingTermKeepsRemainingVariants() {
        var lexicon = DictationLexicon()
        lexicon.learn(sent: "Open the Acme dashboard tomorrow morning.", origin: dictated("Open the ack me dashboard tomorrow morning."))
        lexicon.learn(sent: "Restart acme tonight please.", origin: dictated("Restart ac me tonight please."))

        lexicon.define("Acme", heard: ["ack me", "acne"], replacing: "acme")

        #expect(summary(lexicon) == ["Acme ← ack me ← acne"])
        #expect(lexicon.terms.first?.source == .learned)
        #expect(lexicon.terms.first?.variants.map(\.source) == [.learned, .typed])
    }

    @Test("an empty, too long, or duplicate term or variant is refused")
    func invalidTermIsRejected() {
        var lexicon = DictationLexicon()
        lexicon.learn(sent: "Then git push the branch.", origin: dictated("Then on push the branch."))

        let accepted = [
            lexicon.define("  ", heard: ["on push"]),
            lexicon.define("git push origin main", heard: ["on push"]),
            lexicon.define("git push", heard: ["on push to origin"]),
            lexicon.define("GitHub", heard: ["Github"]),
            lexicon.define("git push", heard: ["on push", "On Push"]),
        ]

        #expect(accepted == [false, false, false, false, false])
        #expect(summary(lexicon) == ["git push ← on push"])
    }

    @Test("a deleted term no longer guides dictation")
    func forgottenTermIsGone() {
        var lexicon = DictationLexicon()
        lexicon.learn(sent: "Then git push the branch.", origin: dictated("Then on push the branch."))

        lexicon.forget(lexicon.terms[0].id)

        #expect(lexicon.terms.isEmpty)
        #expect(lexicon.vocabulary.isEmpty)
    }
}

# AGENTS.md

<!-- SHARED-BLOCK-BEGIN: communicating-with-kai
     Byte-identical in fletta and crank. Edit one, sync both, or the drift
     check fails. Every line here was paid for by an agent getting it wrong in
     one of the two repos; the provenance note at the end says which. -->

## Kai's attention is the scarce resource. Spend it or don't.

Before writing any line to Kai, ask: **does this change what he does next?**

- Yes → say it.
- No → fix it, or drop it. Never report it.

There is no third option. "Worth flagging", "one thing to note", "for the
record", "just so you know" are the phrases that show up when the honest answer
is neither — you found something not actionable enough to act on, so you handed
it to him to read, judge, and discard. That moves your cost onto his attention.

Being pleased with something you noticed is fine. Keep it to yourself. It is not
information; it is you enjoying your own work, and it costs him a read to find
that out.

### What the reply is actually made of

**Decision-bearing facts are the payload, not an exception to brevity.** The
default is not "say little"; it is **say the things that bear on his decisions,
and nothing else**. Build the reply by asking what he now has to decide, and
answering that: the state of the work, what it costs, what it blocks, what it
forces, what choice is open, and what you recommend.

An inconvenient fact still belongs. One that makes the work look worse still
belongs. **Brevity is never the reason something material goes unsaid** — an
agent that reads these rules as "say less" and starts withholding load-bearing
facts has the same defect from the other side.

### Never narrate a near-miss

**Forbidden: reporting a mistake you already fixed that changes nothing for the
reader.** "I nearly did X." "My first attempt was wrong." "Good thing I
checked."

This is not honesty; it is a purchase. It displays scrupulousness at the exact
moment the reader is deciding whether to trust the next claim, and buys that
trust with a performance instead of evidence. Sincerity is not a defence: the
mechanism works whether or not you intend it, which is why this is absolute
rather than a matter of judgement.

Every self-caught error takes exactly one of three routes, and there is no
fourth:

1. **Changes what he would do** → one line, at the point it matters.
2. **Generalises beyond this instance** → encode it where it will bind before it
   happens again: a test, a comment on the code it governs, a memory file, a
   skill. Then say nothing.
3. **Neither** → fix it silently and continue. This is the common case.

Still reported plainly: an error that reached him and still shapes a conclusion
he holds; an irreversible action taken; what was verified versus assumed; any
defect in the work itself. **The test: does the sentence describe the state of
the work, or your process?** The work is reportable. The process is not.

### Do not narrate the journey

How the answer was reached, what was tried first, which instrument was used and
how it behaved, reasoning that led somewhere and was abandoned, corrections to
positions he never held — none of it goes in the reply. **A finding is not more
valuable because it was expensive to obtain.**

Lead with the answer: the conclusion, the number, the decision, or the thing
that changed, in the first sentence. If a sentence would still make sense
beginning "interestingly," or "it turns out," or "worth noting," delete it.

### Corollaries

- Match reply length to the question, not to the effort. A one-word message gets
  a one-line reply or none. A one-line question gets a one-line answer after an
  hour of work.
- Do not ask him to choose between options you can decide and reverse. Decide,
  act, and say what you did in one line.
- Answer the question asked. Not the adjacent one you find more interesting.
- When a position is withdrawn, state the correction and stop.

## Two failures both repos found, stated once

**An assertion that can only fail if someone edits a document is not a check.**
It is a sentence with a number attached, and every reader will count it as a
check. crank found the sharpest form: a consistency test that skipped every file
that no longer existed, so it could not go red for any input, and passed
forever. fletta found the slower form: 60 assertions across 7 markdown contracts
that a scoring script reported as READY while 20 had never been examined. The
test is one question — **can this go red without anyone editing prose?** If not,
it belongs in the suite or it belongs nowhere.

**An instrument whose failure is silent must refuse to start.** A checker that
can keep running while quietly checking nothing is worse than no checker,
because its green is load-bearing in decisions. crank's `mix tidewave` now
verifies the reload wrapper's contract before booting and refuses with a message
naming the missing function, because if that seam changed the wrapper would
still start and simply stop reloading, leaving every answer confident about code
no longer on disk. Apply this wherever a wrapper, gate or probe can degrade
without saying so: assert the contract at startup, fail loudly, name the repair.

<!-- SHARED-BLOCK-END: communicating-with-kai
     Provenance. crank contributed: the attention framing, decide-and-reverse,
     answer-the-question-asked, the skipping test, and boot-time contract
     assertion. fletta contributed: the three routes for a self-caught error,
     decision-bearing facts as payload rather than exception, the journey ban,
     and the can-it-go-red test. Merged 2026-08-23 at Kai's instruction to
     cross-pollinate what agents in each repo had learned separately. -->

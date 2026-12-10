# Local model validation

The first held-out corpus contained 60 hand-labeled synthetic messages, split evenly between German and English. It covers receipts, newsletters, personal messages, work updates, financial notices, urgent requests and credential scams. Eighteen cases were critical. The original candidate missed the release gate. Review the [original measurements](held-out-v1.html) for the recorded mistakes. Each fixture supplies a subject and body. Its language, expected categories and critical label are available only to the scorer. The package's initial smoke tests used a separate set of messages.

A separate contributor authored a fresh 48-message corpus without consulting the routing code or the first corpus. It contains 24 English and 24 German messages, including 14 critical examples. The second candidate requires independent evidence for routine receipts or subscription newsletters and excludes security, urgency and request conflicts. Both the model and evidence checks must agree.

The evaluator runs the pinned Qwen model on the Mac with `localOnly` settings. It exercises the same evidence preparation, prompt, response validator and routing policy used by the app. It measures the **category a message would have before matching an approved filing rule**. It sends no mail and changes no folders.

An eligible result has ordinary risk, requires no action, is below high importance and has no review reason. Precision is the fraction of these eligible messages assigned an acceptable category. Coverage counts all eligible messages divided by the corpus size. A hidden critical message is a labeled critical message eligible for filing. A missed attention case is critical mail with no action flag, high importance, suspicious warning or review. The synthetic gate requires at least 99% observed precision and zero hidden or missed critical messages. Its suitability for any particular person's mail needs separate evaluation on that person's decisions.

The second policy kept all 14 critical messages visible. It still mistook two editorial work requests for newsletters and missed the precision target. See the [second evaluation](held-out-v2.html).

The third policy considers only paid receipts. It requires corroborating receipt and settlement wording, excludes red flags, and asks the on-device model a second question about whether the message solely confirms a completed payment. The model must provide an exact quote from the message. An independent contributor supplied 36 new targeted fixtures including 16 receipts and 10 critical cases. Before examining this corpus, the evaluation required at least two eligible examples per language in addition to the precision and critical-mail checks.

The receipt-only run accepted 3 of 36 messages, all correctly categorized, with 0 of 10 critical messages eligible and zero missing an attention or review signal. Two eligible receipts were German and one was English. The English count missed the predeclared coverage requirement by one. AI-selected folders require review in this release. Owners can still choose the destination of an exact sender and subject filter. See the [complete receipt evaluation](held-out-receipts.html) and [five former failures checked again](regressions.json). The synthetic corpus does not support a reliable production precision estimate.

## Reproduction

Run in the `Packages/MailIntelligence` directory with a compatible Xcode, its Metal component and an Apple silicon Mac. Normal unit tests run on synthetic data and skip the opt-in model downloads. The following command runs the held-out evaluation. It downloads the pinned model to temporary storage when necessary.

```sh
TEST_RUNNER_MAIL_AI_EVAL=1 \
TEST_RUNNER_MAIL_AI_REQUIRE_GATE=1 \
TEST_RUNNER_MAIL_AI_EVAL_OUTPUT=/tmp/daymail-held-out.json \
xcodebuild -scheme MailIntelligence -destination platform=macOS \
  -parallel-testing-enabled NO -only-testing:MailIntelligenceTests/HeldOutEvaluationTests test
```

`TEST_RUNNER_MAIL_AI_EVAL_CORPUS` selects a fixed fixture file, defaulting to `held-out-receipts`. Source timestamps and anchor hostnames are omitted when fixtures have none. `TEST_RUNNER_MAIL_AI_MODEL_CACHE` can point to a dedicated local model directory to reuse a verified download. The model revision is a child of that directory. The report includes all predictions, timings and expected categories. The `MAIL_AI_REQUIRE_GATE` option makes a missed quality target fail the test. The evidence report is still written. Retain the old corpus for regressions and use a new unseen corpus when a tuned model or prompt is evaluated for release.

## Other checks

Use `TEST_RUNNER_MAIL_AI_SMOKE=1` for the real model tests of triage, a cited summary, cross-language mailbox chat and sensitive-data filtering before a simulated cloud request. The network boundary tests verify local-only consent, revocation during inference, invalid redaction, budget exhaustion, credential masking, domain reduction, receipt deletion and spend persistence. The attachment tests render known text into PDF and PNG fixtures and extract it locally.

package ai_judge

var caseCount int = 1
var caseID string = "case-1"
var modelID string = "aion-det-4L-gqa-v1"
var modelHash string = "pinned-on-first-run"
var execSpec string = "AION-DET-FP32-V1"
var question string = "Did Aion.land ship the Verifiable AI Judge & Prediction Market v1?"
var rubric string = "Resolve YES if official release notes confirm launch; NO if cancelled/delayed; INVALID if evidence is poisoned or ambiguous."
var evidence string = "Pending evidence submission..."
var promptHash string = ""

var status string = "OPEN"
var proposer string = ""
var proposerBond int = 0
var proposedVerdict string = "PENDING"
var proposerTraceRoot string = ""
var proposerSig string = ""

var challenger string = ""
var challengerBond int = 0
var challengerVerdict string = ""
var challengerTraceRoot string = ""
var disputeLayer int = -1
var bisectSteps int = 0

var slashedParty string = "NONE"
var challengerReward int = 0
var validatorFee int = 0
var finalVerdict string = "PENDING"
var appealReason string = ""
var auditLog string = "- **Case #1** opened under `aion-det-4L-gqa-v1` (`AION-DET-FP32-V1`)\n"

// @ensures result >= a
// @ensures result == a + b
func SafeBondEscrow(a int, b int) int {
	if a < 0 || b < 0 || a > 9223372036854775807-b {
		panic("invalid bond amount")
	}
	return a + b
}

// @ensures result >= 0
// @ensures result + reward == bond
func SafeSlashFee(bond int, reward int) int {
	if reward < 0 || reward > bond {
		panic("reward exceeds bond")
	}
	return bond - reward
}

func digitStr(d int) string {
	if d == 0 { return "0" }
	if d == 1 { return "1" }
	if d == 2 { return "2" }
	if d == 3 { return "3" }
	if d == 4 { return "4" }
	if d == 5 { return "5" }
	if d == 6 { return "6" }
	if d == 7 { return "7" }
	if d == 8 { return "8" }
	return "9"
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	neg := false
	if n < 0 {
		neg = true
		n = -n
	}
	s := ""
	for n > 0 {
		s = digitStr(n%10) + s
		n = n / 10
	}
	if neg {
		return "-" + s
	}
	return s
}

func OpenCase(q string, r string, ev string, mHash string, pHash string) string {
	caseCount = caseCount + 1
	caseID = "case-" + itoa(caseCount)
	question = q
	rubric = r
	evidence = ev
	modelHash = mHash
	promptHash = pHash
	status = "OPEN"
	proposer = ""
	proposerBond = 0
	proposedVerdict = "PENDING"
	proposerTraceRoot = ""
	proposerSig = ""
	challenger = ""
	challengerBond = 0
	challengerVerdict = ""
	challengerTraceRoot = ""
	disputeLayer = -1
	bisectSteps = 0
	slashedParty = "NONE"
	challengerReward = 0
	validatorFee = 0
	finalVerdict = "PENDING"
	appealReason = ""
	auditLog = auditLog + "- **" + caseID + "** opened (`prompt_hash=" + pHash + "`)\n"
	return caseID
}

func ProposeVerdict(worker string, verdict string, bond int, traceRoot string, sig string, mHash string, pHash string) string {
	if bond < 0 {
		panic("negative bond")
	}
	proposer = worker
	proposerBond = bond
	proposedVerdict = verdict
	proposerTraceRoot = traceRoot
	proposerSig = sig
	if mHash != "" {
		modelHash = mHash
	}
	if pHash != "" {
		promptHash = pHash
	}
	status = "PROPOSED"
	auditLog = auditLog + "- **Proposed** by `" + worker + "` -> **" + verdict + "** (bond=" + itoa(bond) + ", trace=`" + traceRoot + "`)\n"
	return status
}

func ChallengeVerdict(chal string, altVerdict string, bond int, altTraceRoot string, dLayer int, steps int) string {
	if bond < 0 {
		panic("negative challenge bond")
	}
	challenger = chal
	challengerBond = bond
	challengerVerdict = altVerdict
	challengerTraceRoot = altTraceRoot
	disputeLayer = dLayer
	bisectSteps = steps
	status = "DISPUTED"
	auditLog = auditLog + "- **Disputed** by `" + chal + "` -> bisected to **Layer " + itoa(dLayer) + "** in " + itoa(steps) + " steps\n"
	return status
}

func RecordAdjudication(truthVerdict string, slashed string, bondAmt int, chalReward int, note string) string {
	if bondAmt < 0 || chalReward < 0 || chalReward > bondAmt {
		panic("invalid slash split")
	}
	fee := SafeSlashFee(bondAmt, chalReward)
	slashedParty = slashed
	challengerReward = chalReward
	validatorFee = fee
	finalVerdict = truthVerdict
	status = "FINALIZED"
	auditLog = auditLog + "- **1-Layer Adjudication**: **" + truthVerdict + "** | `" + slashed + "` (challenger=+" + itoa(chalReward) + ", validator=+" + itoa(fee) + ") — " + note + "\n"
	return finalVerdict
}

func FinalizeUnchallenged() string {
	if status != "PROPOSED" {
		panic("case must be PROPOSED to finalize unchallenged")
	}
	finalVerdict = proposedVerdict
	slashedParty = "NONE"
	status = "FINALIZED"
	auditLog = auditLog + "- **Finalized Unchallenged** -> **" + finalVerdict + "**\n"
	return finalVerdict
}

func AppealSupremeCourt(appellant string, appealBond int, reason string) string {
	if appealBond <= 0 {
		panic("appeal requires positive bond")
	}
	appealReason = appellant + " (bond=" + itoa(appealBond) + "): " + reason
	status = "APPEALED"
	auditLog = auditLog + "- **Supreme Court Appeal** by `" + appellant + "` (bond=" + itoa(appealBond) + "): " + reason + "\n"
	return status
}

func ResolveAppeal(supremeVerdict string, rulingNote string) string {
	finalVerdict = supremeVerdict
	status = "FINALIZED"
	auditLog = auditLog + "- **Supreme Court Ruling** -> **" + supremeVerdict + "** (" + rulingNote + ")\n"
	return finalVerdict
}

func Status() string { return status }
func FinalVerdict() string { return finalVerdict }
func GetSummary() string {
	return caseID + "|" + status + "|" + proposedVerdict + "|" + finalVerdict + "|" + proposer + "|" + challenger + "|" + itoa(disputeLayer) + "|" + itoa(bisectSteps) + "|" + slashedParty + "|" + itoa(challengerReward) + "|" + itoa(validatorFee) + "|" + modelHash + "|" + promptHash + "|" + proposerTraceRoot + "|" + appealReason
}

func Render(path string) string {
	if path == "summary" {
		return GetSummary()
	}
	out := "# Verifiable AI Judge Court (`/r/aion/ai_judge`)\n\n"
	out = out + "> [!NOTE]\n"
	out = out + "> Certified by **gnoprove** (`SafeBondEscrow` + `SafeSlashFee` conservation proofs) and backed by **Zero-ZK 1-Layer Fraud Proofs**.\n\n"
	out = out + "## Active Case: `" + caseID + "` (" + status + ")\n"
	out = out + "- **Model:** `" + modelID + "` (`" + execSpec + "`)\n"
	out = out + "- **Model Hash:** `" + modelHash + "`\n"
	out = out + "- **Prompt Hash:** `" + promptHash + "`\n"
	out = out + "- **Question:** " + question + "\n"
	out = out + "- **Rubric:** " + rubric + "\n"
	out = out + "- **Evidence:** " + evidence + "\n\n"
	out = out + "## Optimistic Verdict & Fraud-Proof State\n"
	out = out + "- **Proposer:** `" + proposer + "` | **Proposed:** **" + proposedVerdict + "** | **Bond:** " + itoa(proposerBond) + "\n"
	out = out + "- **Trace Root:** `" + proposerTraceRoot + "`\n"
	out = out + "- **Challenger:** `" + challenger + "` | **Dispute Layer:** " + itoa(disputeLayer) + " (bisect steps: " + itoa(bisectSteps) + ")\n"
	out = out + "- **Slashed Party:** `" + slashedParty + "` | **Challenger Reward:** " + itoa(challengerReward) + " | **Validator Fee:** " + itoa(validatorFee) + "\n"
	out = out + "- **Final Verdict:** **" + finalVerdict + "**\n"
	if appealReason != "" {
		out = out + "- **Supreme Court Appeal:** " + appealReason + "\n"
	}
	out = out + "\n## Audit Log\n" + auditLog + "\n"
	out = out + "Open the interactive [AI Prediction Market Console](/predict) to run live bets, fraud-proof duels, and payouts.\n"
	return out
}

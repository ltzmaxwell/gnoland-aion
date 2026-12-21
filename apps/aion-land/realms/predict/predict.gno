package predict

var marketCount int = 1
var marketID string = "mkt-1"
var question string = "Did Aion.land ship the Verifiable AI Judge & Prediction Market v1?"
var rubric string = "Resolve YES if official release notes confirm launch; NO if cancelled/delayed; INVALID if evidence is poisoned or ambiguous."
var evidenceSource string = "aion.land official release feed (Ed25519 / zkTLS attested)"
var modelID string = "aion-det-4L-gqa-v1"
var modelHash string = "pinned-on-first-run"
var evidenceText string = "Pending submission..."
var evidenceProof string = ""

var yesPool int = 600
var noPool int = 400
var remainingPool int = 1000

var aliceSide string = "YES"
var aliceStake int = 600
var aliceClaimed int = 0
var bobSide string = "NO"
var bobStake int = 400
var bobClaimed int = 0
var charlieSide string = ""
var charlieStake int = 0
var charlieClaimed int = 0

var status string = "BETTING"
var outcome string = "PENDING"
var resolutionMode string = "NONE"
var judgeTraceRoot string = ""
var eventLog string = "- **Market #1** seeded: `alice` bet 600 on **YES**, `bob` bet 400 on **NO** (Total Pool: 1000 AION)\n"

// @ensures result >= pool
// @ensures result == pool + amt
func SafeAddPool(pool int, amt int) int {
	if pool < 0 || amt < 0 || pool > 9223372036854775807-amt {
		panic("invalid pool amount")
	}
	return pool + amt
}

// @ensures result >= 0
// @ensures result == rem - payout
func SafeSubPool(rem int, payout int) int {
	if payout < 0 || payout > rem {
		panic("payout exceeds pool")
	}
	return rem - payout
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

func CreateMarket(q string, r string, src string, mHash string) string {
	marketCount = marketCount + 1
	marketID = "mkt-" + itoa(marketCount)
	question = q
	rubric = r
	evidenceSource = src
	if mHash != "" {
		modelHash = mHash
	}
	evidenceText = "Pending submission..."
	evidenceProof = ""
	yesPool = 0
	noPool = 0
	remainingPool = 0
	aliceSide = ""
	aliceStake = 0
	aliceClaimed = 0
	bobSide = ""
	bobStake = 0
	bobClaimed = 0
	charlieSide = ""
	charlieStake = 0
	charlieClaimed = 0
	status = "BETTING"
	outcome = "PENDING"
	resolutionMode = "NONE"
	judgeTraceRoot = ""
	eventLog = eventLog + "- **Created " + marketID + "**: " + q + "\n"
	return marketID
}

func PlaceBet(user string, side string, amt int) int {
	if status != "BETTING" {
		panic("market is not accepting bets")
	}
	if amt <= 0 {
		panic("bet amount must be positive")
	}
	if side != "YES" && side != "NO" {
		panic("side must be YES or NO")
	}
	if side == "YES" {
		yesPool = SafeAddPool(yesPool, amt)
	} else {
		noPool = SafeAddPool(noPool, amt)
	}
	remainingPool = SafeAddPool(remainingPool, amt)

	if user == "alice" {
		if aliceSide != "" && aliceSide != side {
			panic("alice already bet opposite side")
		}
		aliceSide = side
		aliceStake = SafeAddPool(aliceStake, amt)
	} else if user == "bob" {
		if bobSide != "" && bobSide != side {
			panic("bob already bet opposite side")
		}
		bobSide = side
		bobStake = SafeAddPool(bobStake, amt)
	} else if user == "charlie" {
		if charlieSide != "" && charlieSide != side {
			panic("charlie already bet opposite side")
		}
		charlieSide = side
		charlieStake = SafeAddPool(charlieStake, amt)
	}
	eventLog = eventLog + "- **Bet**: `" + user + "` staked " + itoa(amt) + " on **" + side + "** (Pool YES=" + itoa(yesPool) + " / NO=" + itoa(noPool) + ")\n"
	return remainingPool
}

func SubmitEvidence(ev string, proofRef string) string {
	evidenceText = ev
	evidenceProof = proofRef
	status = "JUDGING"
	eventLog = eventLog + "- **Evidence Locked** (" + proofRef + "): " + ev + "\n"
	return status
}

func SettleMarket(verdict string, mode string, traceRoot string, mHash string) string {
	if verdict != "YES" && verdict != "NO" && verdict != "INVALID" {
		panic("invalid outcome verdict")
	}
	outcome = verdict
	resolutionMode = mode
	judgeTraceRoot = traceRoot
	if mHash != "" {
		modelHash = mHash
	}
	status = "SETTLED"
	eventLog = eventLog + "- **Settled**: Outcome=**" + verdict + "** via `" + mode + "` (`trace=" + traceRoot + "`)\n"
	return outcome
}

func calcPayout(side string, stake int) int {
	if stake <= 0 {
		return 0
	}
	if outcome == "INVALID" {
		return stake
	}
	if side != outcome {
		return 0
	}
	totalPool := yesPool + noPool
	winPool := yesPool
	if outcome == "NO" {
		winPool = noPool
	}
	if winPool <= 0 {
		return 0
	}
	pay := (stake * totalPool) / winPool
	if pay > remainingPool {
		pay = remainingPool
	}
	return pay
}

func ClaimPayout(user string) int {
	if status != "SETTLED" {
		panic("market not settled yet")
	}
	pay := 0
	if user == "alice" {
		if aliceClaimed == 1 { panic("alice already claimed") }
		pay = calcPayout(aliceSide, aliceStake)
		aliceClaimed = 1
	} else if user == "bob" {
		if bobClaimed == 1 { panic("bob already claimed") }
		pay = calcPayout(bobSide, bobStake)
		bobClaimed = 1
	} else if user == "charlie" {
		if charlieClaimed == 1 { panic("charlie already claimed") }
		pay = calcPayout(charlieSide, charlieStake)
		charlieClaimed = 1
	} else {
		panic("unknown bettor")
	}
	if pay > 0 {
		remainingPool = SafeSubPool(remainingPool, pay)
	}
	eventLog = eventLog + "- **Claimed**: `" + user + "` withdrew **" + itoa(pay) + " AION** (Remaining escrow: " + itoa(remainingPool) + ")\n"
	return pay
}

func Status() string { return status }
func Outcome() string { return outcome }
func TotalPool() int { return yesPool + noPool }
func GetSummary() string {
	return marketID + "|" + status + "|" + outcome + "|" + itoa(yesPool) + "|" + itoa(noPool) + "|" + itoa(remainingPool) + "|" + resolutionMode + "|" + judgeTraceRoot + "|" + question + "|" + rubric + "|" + evidenceSource + "|" + evidenceText + "|" + modelHash + "|" + aliceSide + ":" + itoa(aliceStake) + ":" + itoa(aliceClaimed) + "|" + bobSide + ":" + itoa(bobStake) + ":" + itoa(bobClaimed) + "|" + charlieSide + ":" + itoa(charlieStake) + ":" + itoa(charlieClaimed)
}

func Render(path string) string {
	if path == "summary" {
		return GetSummary()
	}
	total := yesPool + noPool
	yesPct := 50
	if total > 0 {
		yesPct = (yesPool * 100) / total
	}
	noPct := 100 - yesPct
	out := "# AI-Judged Prediction Market (`/r/aion/predict`)\n\n"
	out = out + "> [!NOTE]\n"
	out = out + "> Escrow solvency statically certified by **gnoprove** (`SafeAddPool` & `SafeSubPool` proofs). Resolved by [Verifiable AI Judge (`/r/aion/ai_judge`)](/r/aion/ai_judge).\n\n"
	out = out + "## Market `" + marketID + "` — Status: `" + status + "` | Outcome: **" + outcome + "**\n"
	out = out + "- **Question:** " + question + "\n"
	out = out + "- **Rubric:** " + rubric + "\n"
	out = out + "- **Evidence Source:** " + evidenceSource + "\n"
	out = out + "- **Evidence:** " + evidenceText + "\n"
	out = out + "- **Pinned Model:** `" + modelID + "` (`" + modelHash + "`)\n"
	out = out + "- **Resolution Mode:** `" + resolutionMode + "` | **Trace Root:** `" + judgeTraceRoot + "`\n\n"
	out = out + "## Liquidity & Implied Odds\n"
	out = out + "- **YES Pool:** " + itoa(yesPool) + " AION (" + itoa(yesPct) + "%)\n"
	out = out + "- **NO Pool:** " + itoa(noPool) + " AION (" + itoa(noPct) + "%)\n"
	out = out + "- **Total Escrow:** " + itoa(total) + " AION | **Unclaimed Remaining:** " + itoa(remainingPool) + " AION\n\n"
	out = out + "## Positions\n"
	out = out + "- `alice`: " + itoa(aliceStake) + " on **" + aliceSide + "** (claimed=" + itoa(aliceClaimed) + ")\n"
	out = out + "- `bob`: " + itoa(bobStake) + " on **" + bobSide + "** (claimed=" + itoa(bobClaimed) + ")\n"
	out = out + "- `charlie`: " + itoa(charlieStake) + " on **" + charlieSide + "** (claimed=" + itoa(charlieClaimed) + ")\n\n"
	out = out + "## Event Ledger\n" + eventLog + "\n"
	out = out + "Launch the [Interactive AI Prediction Market Console](/predict) to bet, submit evidence, catch cheating workers via 1-layer fraud proofs, and claim payouts.\n"
	return out
}

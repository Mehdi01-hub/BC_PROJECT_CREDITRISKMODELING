# CS509 – Credit-Risk Loan Evaluation (Smart Contract Project)

Two Solidity contracts that evaluate loan requests with transparent on-chain rules.
Each request ends in one of three outcomes: **Approved**, **Rejected**, or
**Savings Required** (deposit 20% of the amount into the contract's savings vault, then reapply).
Borrower data arrives through a mock oracle using the request / fulfill pattern.

## Live demonstration

Video (2–3 min): https://drive.google.com/file/d/1GsrOx7_K8K8AgmykNfyEQ0A5bk7rR1Mg/view?usp=sharing

## Report

Full technical report: [`docs/CS509_Credit-Risk_Loan_Project_Report.pdf`](docs/CS509_Credit-Risk_Loan_Project_Report.pdf) (Word version alongside).

![Loan state transitions](docs/state-diagram.png)

## Files

| File | Purpose |
| --- | --- |
| `contracts/CreditOracleMock.sol` | Simulated oracle. The loan contract requests data; the oracle operator submits the borrower's risk factors and a keccak256 hash of the off-chain data file. |
| `contracts/CreditRiskLoan.sol` | Loan requests, decision rules, savings vault, borrower history, events. |

No external libraries or imports. Solidity `^0.8.20`; tested in Remix IDE 2.6.20 with solc 0.8.34, Remix VM (Osaka).

## Decision rules (checked in order)

DTI = monthly debt × 100 ÷ monthly income.

1. Fraud flag, or social trust score < 40 → **Rejected (Untrustworthy)**, permanently flagged.
2. Credit score < 550, or DTI > 50% → **Rejected (High risk)**.
3. Credit score ≥ 700, DTI ≤ 35%, social score ≥ 70 → **Approved (Low risk)**.
4. Otherwise (medium risk): savings ≥ 20% of amount → **Approved**; else **Savings Required**.

Social trust score (computed off-chain by the oracle, 25 points each): holds insurance,
pays taxes on time, contributes to social welfare, involved in social institutions.

## Run in Remix

1. Open https://remix.ethereum.org, create both `.sol` files and paste the code.
2. Solidity Compiler: version 0.8.34 (any 0.8.20+ works), compile both files.
3. Deploy & Run: environment **Remix VM (Osaka)**.
   - Select **account 2** (oracle operator) → deploy `CreditOracleMock`. Copy its address.
   - Select **account 1** (admin) → deploy `CreditRiskLoan` with the oracle address as argument.
   - Select **account 2** → call `setConsumer(<CreditRiskLoan address>)` on the oracle.
4. Accounts 3, 4, 6 and 7 are borrowers; account 5 is used for unauthorized calls.
   (In the recorded run both contracts were deployed from account 2, so it also held the admin role.)

Status codes: 0 None, 1 Pending, 2 Approved, 3 Rejected, 4 SavingsRequired, 5 Cancelled.
Reason codes: 1 LowRisk, 2 HighRisk, 3 Untrustworthy, 4 MediumRiskSavingsNeeded, 5 MediumRiskSavingsMet, 6 BorrowerCancelled.

## Test script (run in this order)

10 ETH = `10000000000000000000`, 5 ETH = `5000000000000000000`.

Synthetic file hashes:
- hash3 `0x734ba6a63abe2a0796402e5f90b713a7e662e36590b3f2758e92fffaff3a8ad4`
- hash4 `0x09ae249ac7634bd73a492c077adc2777bcb2a67724851c710ad08b6cc653a05e`
- hash5 `0x22c5f67bbd176fa1e74945a2b1cef43536286e60e76af10f87616c1ea6e4ab46`
- hash6 `0xdaa6552847849b249a538980742e912e046cbf35ddffe0b3f38e8bd9c2b12bd2`

`fulfillRequest` arguments: `requestId, creditScore, monthlyIncome, monthlyDebt, socialTrustScore, fraudFlag, dataFileHash`.

| ID | Account | Action | Expected |
| --- | --- | --- | --- |
| T1 | any | `nextLoanId`, `paused`, `getBorrowerStatus(acc3)` | 1, false, (0,0,0,false,0) |
| T2 | 3 → 2 | `applyForLoan(10 ETH, 24)`; `fulfillRequest(1, 760, 5000, 1000, 85, false, hash3)` | `getLoan(1)` status 2, reason 1 |
| T3 | 4 → 2 | `applyForLoan(10 ETH, 24)`; `fulfillRequest(2, 640, 4000, 1600, 50, false, hash4)` | status 4, reason 4, DTI 40, requiredSavings 2 ETH |
| T4 | 5 | oracle `fulfillRequest(1, 800, 1, 0, 99, false, hash3)`; `setPaused(true)` | reverts "Oracle: caller is not the oracle operator" and "Loan: caller is not admin" |
| T5 | 4 | `applyForLoan(10 ETH, 24)` | revert "Loan: savings target not met" |
| T6 | 4 → 2 | `depositSavings` (Value: 2 Ether, then set Value back to 0); `applyForLoan(10 ETH, 24)`; `fulfillRequest(3, 640, 4000, 1600, 50, false, hash4)` | status 2, reason 5 |
| T7 | 6 → 2 | `applyForLoan(5 ETH, 12)`; `fulfillRequest(4, 780, 9000, 500, 90, true, hash5)`; apply again | status 3, reason 3, flagged; reapply reverts |
| T8 | 7 → 2 | `applyForLoan(5 ETH, 12)`; `fulfillRequest(5, 720, 3000, 1800, 75, false, hash6)` | status 3, reason 2 (high risk), DTI 60 |

Rejected calls usually stop at gas estimation in Remix with the revert reason shown; record that
behaviour as-is. All transactions exist only in Remix VM and are not visible on Etherscan.

## Notes

- Synthetic data and test ETH only.
- Scope: decisions and records only; no loan funds are disbursed.
- AI assistance (Claude, Anthropic) was used for drafting code and documentation; all logic was reviewed and tested by the author.

// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title CreditRiskLoan
/// @notice Transparent, immutable credit-risk evaluation of loan requests.
///         Each request ends in exactly one of three outcomes:
///           APPROVED          - low risk, trustworthy profile
///           REJECTED          - high risk / low payback chance, or untrustworthy social profile
///           SAVINGS_REQUIRED  - medium risk: borrower must first hold a savings deposit of
///                               SAVINGS_PERCENT of the requested amount, then reapply.
///         Borrower data arrives through CreditOracleMock (request / fulfill pattern).
///         Scope: decision and record keeping only. No loan funds are disbursed.

interface ICreditOracle {
    function requestData(address borrower) external returns (uint256 requestId);
}

contract CreditRiskLoan {
    // ---------------------------------------------------------------- types
    enum Status { None, Pending, Approved, Rejected, SavingsRequired, Cancelled }
    enum Reason { None, LowRisk, HighRisk, Untrustworthy, MediumRiskSavingsNeeded, MediumRiskSavingsMet, BorrowerCancelled }

    struct LoanRequest {
        uint256 id;
        address borrower;
        uint256 amount;          // requested amount in wei (test ETH units)
        uint16  termMonths;
        Status  status;
        Reason  reason;
        uint16  creditScore;     // 300-850, from oracle
        uint256 debtToIncomePct; // monthlyDebt * 100 / monthlyIncome
        uint8   socialTrustScore;// 0-100, from oracle
        uint256 requiredSavings; // set when status == SavingsRequired
        bytes32 dataFileHash;    // hash of the off-chain borrower file used
        uint256 requestedAt;
        uint256 decidedAt;
    }

    // ------------------------------------------------------- public rules
    // Declared as constants so every participant can audit the exact decision rules.
    uint16  public constant MIN_CREDIT_SCORE      = 550; // below -> rejected (high risk)
    uint16  public constant GOOD_CREDIT_SCORE     = 700; // at/above (with other checks) -> approved
    uint256 public constant MAX_DTI_PCT           = 50;  // above -> rejected (high risk)
    uint256 public constant GOOD_DTI_PCT          = 35;  // at/below -> eligible for direct approval
    uint8   public constant MIN_SOCIAL_SCORE      = 40;  // below -> rejected (untrustworthy)
    uint8   public constant GOOD_SOCIAL_SCORE     = 70;  // at/above -> eligible for direct approval
    uint256 public constant SAVINGS_PERCENT       = 20;  // savings needed = 20% of amount
    uint16  public constant MAX_TERM_MONTHS       = 360;

    // --------------------------------------------------------------- state
    address public immutable admin;     // lending institution
    address public immutable oracle;    // CreditOracleMock address
    bool    public paused;
    uint256 public nextLoanId = 1;

    mapping(uint256 => LoanRequest) private loans;           // loanId => request
    mapping(uint256 => uint256)     public  oracleToLoan;     // oracle requestId => loanId
    mapping(address => uint256[])   private history;          // borrower => loanIds
    mapping(address => uint256)     public  activeLoanId;     // pending request, 0 if none
    mapping(address => uint256)     public  savingsBalance;   // vault balance in wei
    mapping(address => uint256)     public  savingsTarget;    // outstanding savings requirement
    mapping(address => bool)        public  flaggedUntrustworthy;

    // -------------------------------------------------------------- events
    event LoanRequested(uint256 indexed loanId, address indexed borrower, uint256 amount, uint16 termMonths, uint256 oracleRequestId);
    event LoanDecided(uint256 indexed loanId, address indexed borrower, Status status, Reason reason, uint16 creditScore, uint256 debtToIncomePct, uint8 socialTrustScore, uint256 requiredSavings);
    event SavingsDeposited(address indexed borrower, uint256 amount, uint256 newBalance);
    event SavingsWithdrawn(address indexed borrower, uint256 amount, uint256 newBalance);
    event LoanCancelled(uint256 indexed loanId, address indexed borrower);
    event Paused(bool isPaused);

    // ----------------------------------------------------------- modifiers
    modifier onlyAdmin() { require(msg.sender == admin, "Loan: caller is not admin"); _; }
    modifier onlyOracle() { require(msg.sender == oracle, "Loan: caller is not the oracle"); _; }
    modifier whenNotPaused() { require(!paused, "Loan: contract is paused"); _; }

    bool private locked;
    modifier nonReentrant() { require(!locked, "Loan: reentrant call"); locked = true; _; locked = false; }

    constructor(address _oracle) {
        require(_oracle != address(0), "Loan: zero oracle address");
        admin = msg.sender;
        oracle = _oracle;
    }

    // ===================================================== borrower actions

    /// @notice Submit a loan request. Triggers an oracle data request.
    function applyForLoan(uint256 amount, uint16 termMonths) external whenNotPaused returns (uint256 loanId) {
        require(msg.sender != admin, "Loan: admin cannot borrow");
        require(amount > 0, "Loan: amount must be > 0");
        require(termMonths > 0 && termMonths <= MAX_TERM_MONTHS, "Loan: invalid term");
        require(!flaggedUntrustworthy[msg.sender], "Loan: borrower flagged as untrustworthy");
        require(activeLoanId[msg.sender] == 0, "Loan: a request is already pending");
        require(savingsBalance[msg.sender] >= savingsTarget[msg.sender], "Loan: savings target not met");

        loanId = nextLoanId++;
        LoanRequest storage l = loans[loanId];
        l.id = loanId;
        l.borrower = msg.sender;
        l.amount = amount;
        l.termMonths = termMonths;
        l.status = Status.Pending;
        l.requestedAt = block.timestamp;

        history[msg.sender].push(loanId);
        activeLoanId[msg.sender] = loanId;

        uint256 reqId = ICreditOracle(oracle).requestData(msg.sender);
        oracleToLoan[reqId] = loanId;

        emit LoanRequested(loanId, msg.sender, amount, termMonths, reqId);
    }

    /// @notice Deposit test ETH into the borrower's savings vault.
    function depositSavings() external payable whenNotPaused {
        require(msg.value > 0, "Loan: deposit must be > 0");
        savingsBalance[msg.sender] += msg.value;
        emit SavingsDeposited(msg.sender, msg.value, savingsBalance[msg.sender]);
    }

    /// @notice Withdraw savings. Blocked while a request is pending so the evaluated
    ///         savings cannot be removed mid-evaluation.
    function withdrawSavings(uint256 amount) external nonReentrant {
        require(activeLoanId[msg.sender] == 0, "Loan: cannot withdraw while a request is pending");
        require(amount > 0 && amount <= savingsBalance[msg.sender], "Loan: invalid withdraw amount");
        savingsBalance[msg.sender] -= amount;                       // effects
        emit SavingsWithdrawn(msg.sender, amount, savingsBalance[msg.sender]);
        (bool ok, ) = payable(msg.sender).call{value: amount}("");  // interaction last
        require(ok, "Loan: transfer failed");
    }

    /// @notice Cancel own pending request (e.g. oracle never answered).
    function cancelPendingRequest() external {
        uint256 loanId = activeLoanId[msg.sender];
        require(loanId != 0, "Loan: no pending request");
        LoanRequest storage l = loans[loanId];
        l.status = Status.Cancelled;
        l.reason = Reason.BorrowerCancelled;
        l.decidedAt = block.timestamp;
        activeLoanId[msg.sender] = 0;
        emit LoanCancelled(loanId, msg.sender);
    }

    // ======================================================= oracle callback

    function fulfillCreditData(
        uint256 requestId,
        uint16 creditScore,
        uint256 monthlyIncome,
        uint256 monthlyDebt,
        uint8 socialTrustScore,
        bool fraudFlag,
        bytes32 dataFileHash
    ) external onlyOracle {
        uint256 loanId = oracleToLoan[requestId];
        require(loanId != 0, "Loan: unknown oracle request");
        LoanRequest storage l = loans[loanId];
        require(l.status == Status.Pending, "Loan: request is not pending");

        uint256 dti = monthlyIncome == 0 ? type(uint256).max : (monthlyDebt * 100) / monthlyIncome;
        l.creditScore = creditScore;
        l.debtToIncomePct = dti;
        l.socialTrustScore = socialTrustScore;
        l.dataFileHash = dataFileHash;
        l.decidedAt = block.timestamp;

        address b = l.borrower;
        activeLoanId[b] = 0;

        // ---- Rule 1: untrustworthy profile -> permanent rejection
        if (fraudFlag || socialTrustScore < MIN_SOCIAL_SCORE) {
            l.status = Status.Rejected;
            l.reason = Reason.Untrustworthy;
            flaggedUntrustworthy[b] = true;
        }
        // ---- Rule 2: high risk / low payback chance -> rejection
        else if (creditScore < MIN_CREDIT_SCORE || dti > MAX_DTI_PCT) {
            l.status = Status.Rejected;
            l.reason = Reason.HighRisk;
        }
        // ---- Rule 3: low risk -> direct approval
        else if (creditScore >= GOOD_CREDIT_SCORE && dti <= GOOD_DTI_PCT && socialTrustScore >= GOOD_SOCIAL_SCORE) {
            l.status = Status.Approved;
            l.reason = Reason.LowRisk;
            savingsTarget[b] = 0;
        }
        // ---- Rule 4: medium risk -> approved only if savings cover SAVINGS_PERCENT of amount
        else {
            uint256 needed = (l.amount * SAVINGS_PERCENT) / 100;
            if (savingsBalance[b] >= needed) {
                l.status = Status.Approved;
                l.reason = Reason.MediumRiskSavingsMet;
                savingsTarget[b] = 0;
            } else {
                l.status = Status.SavingsRequired;
                l.reason = Reason.MediumRiskSavingsNeeded;
                l.requiredSavings = needed;
                savingsTarget[b] = needed; // must be reached before applying again
            }
        }

        emit LoanDecided(loanId, b, l.status, l.reason, creditScore, dti, socialTrustScore, l.requiredSavings);
    }

    // ============================================================ admin

    function setPaused(bool _paused) external onlyAdmin {
        paused = _paused;
        emit Paused(_paused);
    }

    // ============================================================ views

    function getLoan(uint256 loanId) external view returns (LoanRequest memory) {
        require(loans[loanId].id != 0, "Loan: unknown loan id");
        return loans[loanId];
    }

    function getBorrowerHistory(address borrower) external view returns (uint256[] memory) {
        return history[borrower];
    }

    function getBorrowerStatus(address borrower) external view returns (
        uint256 pendingLoanId, uint256 savings, uint256 target, bool untrustworthy, uint256 totalRequests
    ) {
        return (activeLoanId[borrower], savingsBalance[borrower], savingsTarget[borrower],
                flaggedUntrustworthy[borrower], history[borrower].length);
    }
}

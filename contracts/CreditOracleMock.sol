// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title CreditOracleMock
/// @notice Simulates an off-chain data oracle (Chainlink-style request / fulfill pattern)
///         for use in Remix VM, where no real oracle network exists.
///         1. The consumer (CreditRiskLoan) calls requestData(borrower) -> emits DataRequested.
///         2. The oracle node operator (owner) reads the borrower's off-chain data file,
///            then calls fulfillRequest(...) with the extracted factors and the file hash.
///         3. This contract forwards the data to the consumer through a callback.
///         Only synthetic data should be used. Raw personal data never goes on-chain:
///         only derived scores and a keccak256 hash of the data file.

interface ICreditDataConsumer {
    function fulfillCreditData(
        uint256 requestId,
        uint16 creditScore,
        uint256 monthlyIncome,
        uint256 monthlyDebt,
        uint8 socialTrustScore,
        bool fraudFlag,
        bytes32 dataFileHash
    ) external;
}

contract CreditOracleMock {
    address public immutable owner;     // oracle node operator
    address public consumer;            // the only contract allowed to request data
    uint256 public nextRequestId = 1;

    struct Request {
        address borrower;
        bool exists;
        bool fulfilled;
    }

    mapping(uint256 => Request) public requests;

    event ConsumerSet(address indexed consumer);
    event DataRequested(uint256 indexed requestId, address indexed borrower);
    event DataFulfilled(uint256 indexed requestId, address indexed borrower, bytes32 dataFileHash);

    modifier onlyOwner() {
        require(msg.sender == owner, "Oracle: caller is not the oracle operator");
        _;
    }

    constructor() {
        owner = msg.sender;
    }

    /// @notice Link the loan contract that is allowed to request data.
    function setConsumer(address _consumer) external onlyOwner {
        require(_consumer != address(0), "Oracle: zero address");
        consumer = _consumer;
        emit ConsumerSet(_consumer);
    }

    /// @notice Called by the loan contract when a borrower applies.
    function requestData(address borrower) external returns (uint256 requestId) {
        require(msg.sender == consumer, "Oracle: caller is not the registered consumer");
        requestId = nextRequestId++;
        requests[requestId] = Request({borrower: borrower, exists: true, fulfilled: false});
        emit DataRequested(requestId, borrower);
    }

    /// @notice Called by the oracle operator after reading the borrower's off-chain data file.
    function fulfillRequest(
        uint256 requestId,
        uint16 creditScore,
        uint256 monthlyIncome,
        uint256 monthlyDebt,
        uint8 socialTrustScore,
        bool fraudFlag,
        bytes32 dataFileHash
    ) external onlyOwner {
        Request storage r = requests[requestId];
        require(r.exists, "Oracle: unknown request");
        require(!r.fulfilled, "Oracle: request already fulfilled");
        require(creditScore >= 300 && creditScore <= 850, "Oracle: credit score out of range");
        require(socialTrustScore <= 100, "Oracle: social score out of range");
        require(dataFileHash != bytes32(0), "Oracle: missing data file hash");

        r.fulfilled = true; // effects before the external call
        emit DataFulfilled(requestId, r.borrower, dataFileHash);

        ICreditDataConsumer(consumer).fulfillCreditData(
            requestId, creditScore, monthlyIncome, monthlyDebt, socialTrustScore, fraudFlag, dataFileHash
        );
    }
}

// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ISponsor} from "./interfaces/ISponsor.sol";
import {ISponsorRegistry} from "./interfaces/ISponsorRegistry.sol";

/// @title SharedTankPayer: one funded payer vault, many isolated sponsorship tenants
/// @notice Every Pharos payer must keep W = M * G * P locked in SponsorRegistry before it can sponsor any 0x53
///         transaction (~20 PHRS at 1 gwei on Atlantic). SharedTank lets one operator-funded vault carry W for
///         many tenants (dApps, agents, RWA front ends). Each tenant deposits only what it spends and sets its own
///         policy: target/selector allowlist with per-selector gas caps, gas price cap, user allowlist,
///         EIP-712 vouchers, cooldown and per-user windowed caps.
///
/// Accounting model
/// - `willPay` cannot see gasUsed, so it reserves `cost = ctx.gasLimit * tx.gasprice` from the tenant's credit.
/// - The registry settles the real `gasUsed * effectiveGasPrice` from the vault at block end.
/// - `checkpoint()` is permissionless. It reads the registry's locked balance, derives what the pool actually
///   paid since the last checkpoint, and refunds every tenant's unused reservation pro rata. The registry is
///   the source of truth, so no keeper is trusted. Refunds are exact for the pool and proportional per tenant.
/// - Invariant: lockedBalance - sum(tenant credit) - sum(unsettled reservation headroom) >= operator float.
///   Tenant activity can never pull the vault below the float, which is sized to keep the vault >= W.
///
/// Parallel-execution discipline
/// - `willPay` writes exactly two slots: the (tenant, user) slot and the tenant ledger slot. It makes no
///   external calls and writes no global state. Different tenants never touch shared storage. This is a design
///   property, not a measured throughput claim.
///
/// Registry constraints this contract is built around
/// - Withdrawals are full-balance only, and a pending withdrawal makes the vault ineligible for every tenant.
///   Tenant exits are therefore batched into operator maintenance windows (`startMaintenance` /
///   `finishMaintenance`), during which sponsorship is paused.
contract SharedTankPayer is ISponsor, EIP712, Ownable2Step {
    // ------------------------------------------------------------------------------------------------ constants

    bytes4 public constant ERC165_ID = 0x01ffc9a7;
    bytes4 public constant ISPONSOR_ID = 0x1e0cf379; // == willPay selector, the only ISponsor function

    uint256 public constant MAX_TENANTS = 64; // bounds the checkpoint loop
    uint256 public constant MIN_TENANT_DEPOSIT = 0.01 ether;

    uint256 internal constant PD_TENANT_ONLY = 4; // payerData = tenantId (uint32)
    uint256 internal constant PD_VOUCHER = 93; // tenantId | expiry (uint64) | maxCost (uint128) | sig (65)

    bytes32 public constant VOUCHER_TYPEHASH =
        keccak256("Voucher(uint32 tenant,address sender,uint64 nonce,bytes32 callsHash,uint128 maxCost,uint64 expiry)");

    ISponsorRegistry public immutable registry;

    // ------------------------------------------------------------------------------------------------ types

    /// @notice Why a request would be refused. Returned by `preview`. `willPay` returns false and keeps no trace.
    enum Deny {
        NONE,
        PAUSED,
        MAINTENANCE,
        WRONG_CHAIN,
        NOT_SENDER, // ctx.sender != msg.sender, or msg.sender != tx.origin (a contract relaying a direct call)
        BAD_CALLS, // calls.length != 1
        VALUE_NOT_ZERO,
        BAD_PAYER_DATA,
        UNKNOWN_TENANT,
        TENANT_INACTIVE,
        TARGET_NOT_ALLOWED, // (target, selector) not on the tenant allowlist
        GAS_LIMIT_TOO_HIGH, // ctx.gasLimit above the per-selector cap
        GAS_PRICE_TOO_HIGH,
        NOT_ALLOWLISTED,
        VOUCHER_EXPIRED,
        VOUCHER_COST, // reservation above the voucher's maxCost
        VOUCHER_USED,
        BAD_VOUCHER,
        COOLDOWN,
        USER_CAP,
        TENANT_BUDGET
    }

    /// @notice Tenant policy. Written only by the tenant admin, never by `willPay`.
    struct TenantConfig {
        address admin;
        address signer; // nonzero: every request needs an EIP-712 voucher from this signer
        uint64 maxGasPrice; // cap on tx.gasprice (wei)
        uint32 cooldown; // seconds between sponsored calls per user (0 = none)
        uint32 window; // seconds per per-user cap window (0 = lifetime)
        uint96 perUserCap; // max reserved wei per user per window (0 = none)
        bool requireAllowlist;
        bool active;
        bool exiting; // set by requestExit; frozen until the next maintenance pays it out
    }

    /// @notice Hot per-tenant ledger, packed into one slot.
    struct TenantLedger {
        uint96 credit; // spendable wei
        uint96 reservedSince; // wei reserved since the last checkpoint (refund basis)
        uint64 lastReserveBlock; // a checkpoint may not run in a block that has unsettled reservations
    }

    /// @notice Hot per-(tenant, user) state, packed into one slot.
    struct UserState {
        uint96 spent; // reserved wei in the current window
        uint32 windowId;
        uint32 lastCall; // timestamp of the last sponsored call
        bool allowed; // allowlist flag (written by the tenant admin)
    }

    // ------------------------------------------------------------------------------------------------ storage

    uint32 public tenantCount;
    bool public paused;
    bool public maintenance;

    uint256 public lastLocked; // registry locked balance at the last checkpoint
    uint256 public depositsSince; // tenant/operator deposits through this contract since the last checkpoint

    mapping(uint32 => TenantConfig) public tenantConfig;
    mapping(uint32 => TenantLedger) public ledger;
    mapping(uint32 => mapping(address => UserState)) public userState;
    mapping(uint32 => mapping(address => mapping(bytes4 => uint64))) public gasCap; // 0 = not allowed
    mapping(bytes32 => bool) public voucherUsed;
    mapping(address => uint256) public payout; // pull payments after maintenance

    uint256 public totalPayout; // sum of unclaimed payout

    // ------------------------------------------------------------------------------------------------ events

    event Sponsored(
        uint32 indexed tenant,
        address indexed sender,
        address indexed target,
        bytes4 selector,
        uint64 nonce,
        uint64 gasLimit, // ctx field 4, echoed so every receipt records the layout the node passed
        uint256 maxFeePerGas, // ctx field 5
        uint256 maxPriorityFeePerGas, // ctx field 6
        uint256 gasPrice, // tx.gasprice seen inside willPay
        uint256 reserved
    );
    event TenantCreated(uint32 indexed tenant, address indexed admin, address signer);
    event TenantConfigured(uint32 indexed tenant);
    event GasCapSet(uint32 indexed tenant, address indexed target, bytes4 indexed selector, uint64 cap);
    event UserAllowed(uint32 indexed tenant, address indexed user, bool allowed);
    event Deposited(uint32 indexed tenant, address indexed from, uint256 amount);
    event FloatFunded(address indexed from, uint256 amount);
    event ExitRequested(uint32 indexed tenant);
    event Checkpoint(uint256 locked, uint256 realizedSpend, uint256 totalReserved, uint256 refunded);
    event MaintenanceStarted(uint256 withdrawn);
    event MaintenanceFinished(uint256 relocked, uint256 paidOut, bool retired);
    event PausedSet(bool paused);
    event PayoutWithdrawn(address indexed to, uint256 amount);

    // ------------------------------------------------------------------------------------------------ errors

    error NotTenantAdmin();
    error TenantLimit();
    error DepositTooSmall();
    error UnknownTenant();
    error TenantClosed();
    error Overflow();
    error InMaintenance();
    error NotInMaintenance();
    error SettlementPending(uint32 tenant);
    error NothingToPay();
    error TransferFailed();

    // ------------------------------------------------------------------------------------------------ setup

    constructor(ISponsorRegistry registry_, address owner_) EIP712("SharedTank", "1") Ownable(owner_) {
        registry = registry_;
    }

    modifier onlyTenantAdmin(uint32 t) {
        if (t == 0 || t > tenantCount) revert UnknownTenant();
        if (msg.sender != tenantConfig[t].admin) revert NotTenantAdmin();
        _;
    }

    modifier notInMaintenance() {
        if (maintenance) revert InMaintenance();
        _;
    }

    /// @notice Receives the registry payout on `claim`. Open to any sender on purpose: if the live registry pays
    ///         out from another address, a sender check would make `claim` revert and strand the vault. Anything
    ///         else sent here is operator float, relocked or paid out by `finishMaintenance`.
    receive() external payable {}

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == ERC165_ID || id == ISPONSOR_ID;
    }

    // ------------------------------------------------------------------------------------------------ willPay

    /// @inheritdoc ISponsor
    function willPay(PaymentContext calldata ctx) external returns (bool) {
        Eval memory e = _evaluate(ctx, msg.sender, tx.origin, tx.gasprice);
        if (e.code != Deny.NONE) return false;

        // Slot 1 of 2: (tenant, user). Saturating: with no cap and a lifetime window, spent is informational.
        // Both slots are written with one SSTORE each: legacy codegen would emit one read-modify-write per field.
        UserState memory us = e.user;
        uint256 spent = uint256(us.spent) + e.cost;
        if (spent > type(uint96).max) spent = type(uint96).max;
        UserState storage uSlot = userState[e.tenant][ctx.sender];
        uint256 uPacked = spent | (uint256(us.windowId) << 96) | (block.timestamp & 0xffffffff) << 128
            | (us.allowed ? uint256(1) << 160 : 0);
        assembly ("memory-safe") {
            sstore(uSlot.slot, uPacked)
        }

        // Slot 2 of 2: tenant ledger. credit >= cost was checked in _evaluate; credit + reservedSince is bounded by
        // total deposits, which fit in uint96.
        TenantLedger storage lSlot = ledger[e.tenant];
        TenantLedger memory l = lSlot;
        uint256 lPacked;
        unchecked {
            lPacked = uint256(l.credit - e.cost) | uint256(l.reservedSince + e.cost) << 96
                | (block.number & 0xffffffffffffffff) << 192;
        }
        assembly ("memory-safe") {
            sstore(lSlot.slot, lPacked)
        }

        // Only voucher tenants write this third, unique-per-request slot.
        if (e.voucherDigest != bytes32(0)) voucherUsed[e.voucherDigest] = true;

        _emitSponsored(e.tenant, ctx, e.cost);
        return true;
    }

    function _emitSponsored(uint32 t, PaymentContext calldata ctx, uint96 cost) private {
        Call calldata c = ctx.calls[0];
        emit Sponsored(
            t,
            ctx.sender,
            c.to,
            _selector(c.data),
            ctx.nonce,
            ctx.gasLimit,
            ctx.maxFeePerGas,
            ctx.maxPriorityFeePerGas,
            tx.gasprice,
            cost
        );
    }

    /// @notice Dry-run of the policy for a request `ctx.sender` would send at `gasPrice`.
    /// @dev Preflight tools should call this rather than `eth_call`-ing `willPay`: `eth_call` runs with a zero
    ///      gas price unless told otherwise, which makes every fee-based check look permissive.
    function preview(PaymentContext calldata ctx, uint256 gasPrice) external view returns (Deny code, uint96 cost) {
        Eval memory e = _evaluate(ctx, ctx.sender, ctx.sender, gasPrice);
        return (e.code, e.cost);
    }

    struct Eval {
        Deny code;
        uint32 tenant;
        uint96 cost;
        bytes32 voucherDigest;
        UserState user;
    }

    function _evaluate(PaymentContext calldata ctx, address caller, address origin, uint256 gasPrice)
        internal
        view
        returns (Eval memory e)
    {
        e.code = _checkEnvelope(ctx, caller, origin);
        if (e.code != Deny.NONE) return e;
        e.tenant = uint32(bytes4(ctx.payerData[0:4]));
        (e.code, e.cost) = _checkCall(e.tenant, ctx, gasPrice);
        if (e.code != Deny.NONE) return e;

        TenantConfig storage cfg = tenantConfig[e.tenant];
        if (cfg.signer != address(0)) {
            (e.code, e.voucherDigest) = _checkVoucher(e.tenant, ctx, e.cost, cfg.signer);
            if (e.code != Deny.NONE) return e;
        } else if (ctx.payerData.length != PD_TENANT_ONLY) {
            e.code = Deny.BAD_PAYER_DATA;
            return e;
        }
        (e.code, e.user) = _checkUser(e.tenant, ctx.sender, e.cost);
    }

    /// @dev Pause, chain, sender binding, call shape, value and payerData framing.
    function _checkEnvelope(PaymentContext calldata ctx, address caller, address origin) internal view returns (Deny) {
        if (paused) return Deny.PAUSED;
        if (maintenance) return Deny.MAINTENANCE;
        if (ctx.chainId != block.chainid) return Deny.WRONG_CHAIN;
        // Under 0x53 the node calls with msg.sender == tx.origin == ctx.sender. A plain call from an EOA looks the
        // same and can only spend that EOA's own allowance. A contract relaying a crafted ctx is refused here.
        if (ctx.sender != caller || caller != origin) return Deny.NOT_SENDER;
        if (ctx.calls.length != 1) return Deny.BAD_CALLS;
        if (ctx.calls[0].value != 0) return Deny.VALUE_NOT_ZERO;
        uint256 len = ctx.payerData.length;
        if (len != PD_TENANT_ONLY && len != PD_VOUCHER) return Deny.BAD_PAYER_DATA;
        uint32 t = uint32(bytes4(ctx.payerData[0:4]));
        if (t == 0 || t > tenantCount) return Deny.UNKNOWN_TENANT;
        return Deny.NONE;
    }

    /// @dev Tenant state, (target, selector) allowlist, per-selector gas cap, gas price cap, reservation size.
    function _checkCall(uint32 t, PaymentContext calldata ctx, uint256 gasPrice) internal view returns (Deny, uint96) {
        TenantConfig storage cfg = tenantConfig[t];
        if (!cfg.active || cfg.exiting) return (Deny.TENANT_INACTIVE, 0);
        Call calldata c = ctx.calls[0];
        uint64 cap = gasCap[t][c.to][_selector(c.data)];
        if (cap == 0) return (Deny.TARGET_NOT_ALLOWED, 0);
        if (ctx.gasLimit > cap) return (Deny.GAS_LIMIT_TOO_HIGH, 0);
        if (gasPrice > cfg.maxGasPrice) return (Deny.GAS_PRICE_TOO_HIGH, 0);
        // gasLimit fits uint64 and gasPrice <= maxGasPrice fits uint64, so the product fits uint128.
        uint256 cost = uint256(ctx.gasLimit) * gasPrice;
        if (cost > type(uint96).max) return (Deny.TENANT_BUDGET, 0);
        return (Deny.NONE, uint96(cost));
    }

    /// @dev Allowlist, cooldown, per-user windowed cap and tenant credit. Returns the user slot to write.
    function _checkUser(uint32 t, address sender, uint96 cost) internal view returns (Deny, UserState memory us) {
        TenantConfig storage cfg = tenantConfig[t];
        us = userState[t][sender];
        if (cfg.requireAllowlist && !us.allowed) return (Deny.NOT_ALLOWLISTED, us);
        if (cfg.cooldown != 0 && us.lastCall != 0 && block.timestamp < uint256(us.lastCall) + cfg.cooldown) {
            return (Deny.COOLDOWN, us);
        }
        uint32 wid = cfg.window == 0 ? 0 : uint32(block.timestamp / cfg.window);
        if (us.windowId != wid) {
            us.windowId = wid;
            us.spent = 0;
        }
        if (cfg.perUserCap != 0 && uint256(us.spent) + cost > cfg.perUserCap) return (Deny.USER_CAP, us);
        if (ledger[t].credit < cost) return (Deny.TENANT_BUDGET, us);
        return (Deny.NONE, us);
    }

    // ------------------------------------------------------------------------------------------------ vouchers

    /// @dev payerData = tenantId (4) | expiry (8) | maxCost (16) | signature r,s,v (65).
    ///      The voucher binds chain and payer (EIP-712 domain), tenant, sender, sender nonce, the exact call
    ///      (target, value, calldata hash), a cost ceiling and an expiry. Each digest is single-use, which also
    ///      blocks replay through direct (non-0x53) calls to willPay, where ctx.nonce is caller-chosen.
    function _checkVoucher(uint32 t, PaymentContext calldata ctx, uint96 cost, address expectedSigner)
        internal
        view
        returns (Deny, bytes32 digest)
    {
        bytes calldata pd = ctx.payerData;
        if (pd.length != PD_VOUCHER) return (Deny.BAD_PAYER_DATA, 0);
        uint64 expiry = uint64(bytes8(pd[4:12]));
        uint128 maxCost = uint128(bytes16(pd[12:28]));
        if (block.timestamp > expiry) return (Deny.VOUCHER_EXPIRED, 0);
        if (cost > maxCost) return (Deny.VOUCHER_COST, 0);
        digest = voucherDigestOf(t, ctx.sender, ctx.nonce, callsHashOf(ctx.calls[0]), maxCost, expiry);
        if (voucherUsed[digest]) return (Deny.VOUCHER_USED, 0);
        (address signer, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, pd[28:93]);
        if (err != ECDSA.RecoverError.NoError || signer != expectedSigner) return (Deny.BAD_VOUCHER, 0);
        return (Deny.NONE, digest);
    }

    function callsHashOf(Call calldata c) public pure returns (bytes32) {
        return keccak256(abi.encode(c.to, c.value, keccak256(c.data)));
    }

    function voucherDigestOf(
        uint32 tenant,
        address sender,
        uint64 nonce,
        bytes32 callsHash,
        uint128 maxCost,
        uint64 expiry
    ) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(abi.encode(VOUCHER_TYPEHASH, tenant, sender, nonce, callsHash, maxCost, expiry))
        );
    }

    // ------------------------------------------------------------------------------------------------ tenants

    /// @notice Open a tenant. Anyone can, with a minimum first deposit, up to MAX_TENANTS.
    function createTenant(
        address admin,
        address signer,
        uint64 maxGasPrice,
        uint32 cooldown,
        uint32 window,
        uint96 perUserCap,
        bool requireAllowlist
    ) external payable notInMaintenance returns (uint32 t) {
        if (tenantCount >= MAX_TENANTS) revert TenantLimit();
        if (msg.value < MIN_TENANT_DEPOSIT) revert DepositTooSmall();
        t = ++tenantCount;
        tenantConfig[t] = TenantConfig({
            admin: admin,
            signer: signer,
            maxGasPrice: maxGasPrice,
            cooldown: cooldown,
            window: window,
            perUserCap: perUserCap,
            requireAllowlist: requireAllowlist,
            active: true,
            exiting: false
        });
        emit TenantCreated(t, admin, signer);
        _deposit(t, msg.value);
    }

    /// @notice Add credit to a tenant. Anyone may top up any open tenant.
    function deposit(uint32 t) external payable notInMaintenance {
        if (t == 0 || t > tenantCount) revert UnknownTenant();
        if (tenantConfig[t].exiting) revert TenantClosed();
        _deposit(t, msg.value);
    }

    function _deposit(uint32 t, uint256 amount) internal {
        TenantLedger storage l = ledger[t];
        uint256 next = uint256(l.credit) + l.reservedSince + amount;
        if (next > type(uint96).max) revert Overflow();
        l.credit += uint96(amount);
        depositsSince += amount;
        registry.lock{value: amount}();
        emit Deposited(t, msg.sender, amount);
    }

    function configureTenant(
        uint32 t,
        address signer,
        uint64 maxGasPrice,
        uint32 cooldown,
        uint32 window,
        uint96 perUserCap,
        bool requireAllowlist,
        bool active
    ) external onlyTenantAdmin(t) {
        TenantConfig storage cfg = tenantConfig[t];
        if (cfg.exiting) revert TenantClosed();
        cfg.signer = signer;
        cfg.maxGasPrice = maxGasPrice;
        cfg.cooldown = cooldown;
        cfg.window = window;
        cfg.perUserCap = perUserCap;
        cfg.requireAllowlist = requireAllowlist;
        cfg.active = active;
        emit TenantConfigured(t);
    }

    function transferTenantAdmin(uint32 t, address newAdmin) external onlyTenantAdmin(t) {
        tenantConfig[t].admin = newAdmin;
        emit TenantConfigured(t);
    }

    /// @param cap Max ctx.gasLimit for calls to (target, selector); 0 removes the pair. Use bytes4(0) for calldata < 4 bytes.
    function setGasCap(uint32 t, address target, bytes4 selector, uint64 cap) external onlyTenantAdmin(t) {
        gasCap[t][target][selector] = cap;
        emit GasCapSet(t, target, selector, cap);
    }

    function setAllowed(uint32 t, address[] calldata users, bool allowed) external onlyTenantAdmin(t) {
        for (uint256 i; i < users.length; ++i) {
            userState[t][users[i]].allowed = allowed;
            emit UserAllowed(t, users[i], allowed);
        }
    }

    /// @notice Stop sponsoring for this tenant and queue its remaining credit for payout at the next maintenance.
    function requestExit(uint32 t) external onlyTenantAdmin(t) {
        tenantConfig[t].exiting = true;
        tenantConfig[t].active = false;
        emit ExitRequested(t);
    }

    // ------------------------------------------------------------------------------------------------ true-up

    /// @notice Refund unused reservations from the registry's real settled balance. Anyone may call.
    /// @dev Must run in a later block than the last reservation, because settlement happens at block end.
    ///      realized = lastLocked + depositsSince - lockedNow is what the vault actually paid. If that is
    ///      negative, an external top-up arrived (e.g. `lockFor` by a third party). That inflow is left in the
    ///      vault as operator float, and reservations are refunded in full.
    function checkpoint() public notInMaintenance {
        _checkpoint();
    }

    function _checkpoint() internal {
        uint256 lockedNow = registry.lockedBalanceOf(address(this));
        uint32 n = tenantCount;
        uint256 totalReserved;
        for (uint32 t = 1; t <= n; ++t) {
            TenantLedger storage l = ledger[t];
            if (l.reservedSince == 0) continue;
            if (l.lastReserveBlock >= block.number) revert SettlementPending(t);
            totalReserved += l.reservedSince;
        }

        uint256 inflowBase = lastLocked + depositsSince;
        uint256 realized = inflowBase > lockedNow ? inflowBase - lockedNow : 0;
        if (realized > totalReserved) realized = totalReserved; // cannot exceed what willPay approved

        uint256 refunded;
        if (totalReserved != 0) {
            for (uint32 t = 1; t <= n; ++t) {
                TenantLedger storage l = ledger[t];
                uint256 r = l.reservedSince;
                if (r == 0) continue;
                uint256 refund = r - (r * realized + totalReserved - 1) / totalReserved; // round spend up
                l.credit += uint96(refund); // refund <= r, and credit + r already fit
                l.reservedSince = 0;
                refunded += refund;
            }
        }

        lastLocked = lockedNow;
        depositsSince = 0;
        emit Checkpoint(lockedNow, realized, totalReserved, refunded);
    }

    // ------------------------------------------------------------------------------------------------ operator

    /// @notice Operator float: funds that keep the vault at or above the water level. Not tenant credit.
    function fundFloat() external payable notInMaintenance {
        depositsSince += msg.value;
        registry.lock{value: msg.value}();
        emit FloatFunded(msg.sender, msg.value);
    }

    function setPaused(bool p) external onlyOwner {
        paused = p;
        emit PausedSet(p);
    }

    /// @notice P in W = M * G * P. Must be >= the network base fee, or no 0x53 tx can pay.
    function setVaultMaxGasPrice(uint256 p) external onlyOwner {
        registry.setMaxGasPrice(p);
    }

    /// @notice Settle, then request a full registry withdrawal. Sponsorship stops for ALL tenants until
    ///         `finishMaintenance` relocks. This is a registry constraint.
    function startMaintenance() external onlyOwner notInMaintenance {
        _checkpoint();
        maintenance = true;
        uint256 amount = registry.lockedBalanceOf(address(this));
        registry.withdraw(amount);
        emit MaintenanceStarted(amount);
    }

    /// @notice Claim the withdrawal, pay out exiting tenants (or everyone if `retire`), and relock the rest.
    function finishMaintenance(bool retire) external onlyOwner {
        if (!maintenance) revert NotInMaintenance();
        registry.claim();

        uint256 paid;
        uint32 n = tenantCount;
        for (uint32 t = 1; t <= n; ++t) {
            TenantConfig storage cfg = tenantConfig[t];
            if (!(retire || cfg.exiting)) continue;
            uint256 c = ledger[t].credit; // reservedSince is 0 after the checkpoint in startMaintenance
            if (c == 0) continue;
            ledger[t].credit = 0;
            cfg.exiting = true;
            cfg.active = false;
            payout[cfg.admin] += c;
            paid += c;
        }
        totalPayout += paid;

        uint256 rest = address(this).balance - totalPayout;
        if (retire) {
            payout[owner()] += rest;
            totalPayout += rest;
            rest = 0;
        } else if (rest != 0) {
            registry.lock{value: rest}();
        }

        maintenance = false;
        lastLocked = registry.lockedBalanceOf(address(this));
        depositsSince = 0;
        emit MaintenanceFinished(rest, paid, retire);
    }

    function withdrawPayout() external {
        uint256 amount = payout[msg.sender];
        if (amount == 0) revert NothingToPay();
        payout[msg.sender] = 0;
        totalPayout -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();
        emit PayoutWithdrawn(msg.sender, amount);
    }

    // ------------------------------------------------------------------------------------------------ views

    /// @notice Locked balance not owed to tenants (credit plus unsettled reservations): the operator float.
    function floatBalance() external view returns (int256) {
        uint256 owed;
        for (uint32 t = 1; t <= tenantCount; ++t) {
            owed += uint256(ledger[t].credit) + ledger[t].reservedSince;
        }
        return int256(registry.lockedBalanceOf(address(this))) - int256(owed);
    }

    function _selector(bytes calldata data) internal pure returns (bytes4) {
        return data.length < 4 ? bytes4(0) : bytes4(data[0:4]);
    }
}

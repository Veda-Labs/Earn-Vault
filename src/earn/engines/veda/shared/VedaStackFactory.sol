// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IEarnVault } from "../../../../interfaces/earn/IEarnVault.sol";
import { EngineMigrationMode } from "../../../../interfaces/earn/EarnVaultTypes.sol";
import { IEarnEngine } from "../../../../interfaces/earn/engines/IEarnEngine.sol";
import {
    IVedaForwarderSteward,
    IVedaStackAuthorizer,
    IVedaVaultRegistry
} from "../../../../interfaces/earn/engines/IVedaVaultRegistry.sol";
import { ITIP403PolicyCreator } from "../../../../interfaces/external/tempo/ITIP403PolicyCreator.sol";
import {
    ALWAYS_ALLOW_POLICY_ID,
    ITIP20PolicyAccess,
    ITIP403Registry,
    TIP403_REGISTRY_ADDRESS,
    WHITELIST_POLICY_TYPE
} from "../../../../interfaces/external/tempo/ITIP403Registry.sol";
import { IBoringQueue } from "../../../../interfaces/external/veda/IBoringQueue.sol";
import { IBoringSettlement } from "../../../../interfaces/external/veda/IBoringSettlement.sol";
import { IBoringSolver } from "../../../../interfaces/external/veda/IBoringSolver.sol";
import { IAuth, IAuthority } from "../../../../interfaces/external/veda/IRolesAuthority.sol";
import { ITeller } from "../../../../interfaces/external/veda/ITeller.sol";
import { IVedaPeripheryRegistry } from "../../../../interfaces/external/veda/IVedaPeripheryRegistry.sol";
import { EarnFactory } from "../../../core/EarnFactory.sol";
import { EarnFees } from "../../../core/EarnFees.sol";
import { EarnVault } from "../../../core/EarnVault.sol";
import { VedaEngine } from "../VedaEngine.sol";
import { VedaForwardingSolver } from "../VedaForwardingSolver.sol";
import { VedaEngineDeployer, VedaForwardingSolverDeployer } from "./VedaStackDeployers.sol";

/// @title VedaStackFactory
/// @notice Builds complete Earn stacks on one BoringVault without a transaction from the vault's
///         administrator. It can also prepare a replacement Engine for an existing EarnVault when
///         that vault's current operator approves the binding.
///
/// @dev THE ENGINE IS THE RELEASED ONE. Every stack runs an unmodified `VedaEngine` whose periphery
///      registry is the vault's {VedaVaultRegistry}. The engine caches the tuple published when it is
///      built, and from then on its owner alone activates a later publication, as for any
///      `VedaEngine`. This contract adds nothing to the engine and changes none of its rules.
///
///      WHAT THE VAULT'S ADMINISTRATOR TRUSTS, ONCE. The administrator names this factory on its
///      `authorizer`, a {VedaRoleGranter}, having reviewed this contract's code and wiring: the
///      granter checks only that a factory reports the right registry and itself. From then on this
///      contract decides which addresses receive the engine and forwarder roles. It gives those roles
///      only to contracts it built itself:
///      - an engine comes from the pinned engine deployer in this contract's own call and is owned by
///        this contract until binding. A fresh stack binds to the EarnVault the pinned `EarnFactory`
///        just produced; a migration candidate is committed at deployment to the contract the
///        operator names as an existing EarnVault, and binds only when the account that contract
///        reports as its operator calls here. Nothing proves that contract is an EarnVault, so a
///        candidate is bounded like a fresh stack: by the operator that deployed it still being the
///        operator, and by {requiredStackOwner}. This contract never
///        authorizes an engine it did not own from construction to binding;
///      - a forwarding solver comes from the pinned forwarder deployer, is fixed to one recorded
///        engine and the vault's published Queue, Teller and stock solver, and is owned by the
///        deployment-fixed `forwarderOwner`.
///      It is not the vault's owner, holds no role, and has no path to the BoringVault.
///
///      WHO CALLS IT. `operator` builds stacks and inert migration candidates, and never may be opened
///      to everyone: an engine's
///      deposits and exits skip the Teller's share lock, so anyone a stack admits can enter before a
///      rate update and leave after it at the other holders' expense, and each stack picks its own
///      fees and EarnShare transfer policy. The operator chooses each stack's owner, fees, controls,
///      rate age bound and transfer policy. This contract restricts two of those: the owner, once
///      the administrator has set {requiredStackOwner}, and the transfer policy, always. A stack's
///      EarnShare must carry a TIP-403 whitelist that someone administers, so no stack is open to
///      every account and an account can be taken off a stack's list. This contract names no list of
///      its own: the operator picks the list and so, through it, who administers it and who is on
///      it. Neither rule removes that exposure from a stack the operator builds for itself. That is
///      the whole reach of a leaked
///      operator key: stacks of its choosing, with that timing exposure, which dilutes every holder of
///      the BoringVault, and further forwarding solvers for existing stacks, which settle nothing until
///      an engine's owner admits them. It never reaches a role, the registry, another stack's settings
///      or vault custody. The vault's pausers, and its administrator, can
///      revoke an engine or a forwarder and pause new registrations; pausing also blocks migration
///      candidate finalization. Pausing is the first response to a leaked operator, since it stops
///      every operator call at once. Only the administrator
///      reinstates, resumes, or replaces the operator. Pausers are the accounts the BoringVault's
///      authority allows to call the pausing function on this contract. The administrator can also
///      close a factory to new stacks, which is how a replaced factory is retired: it then deploys no
///      engine and finalizes no new stack, still builds the forwarding solvers its existing stacks need
///      after a publication, and still lets an EarnVault's operator finalize a migration candidate
///      deployed before it closed.
///
///      ONE CALL OR TWO. `createStack` does everything in one transaction. Where a chain's
///      per-transaction gas cap is below that, `deployEngine` then `finalizeStack` do the same in two;
///      between them the engine is owned by this contract, bound to nothing and authorized for nothing.
///      An engine fixes its modules when it is deployed, so one left pending across a publication is
///      refused by `finalizeStack` and a new one is deployed under a new job id. The canonical
///      `EarnFactory` is open to anyone, so someone who sees a pending `finalizeStack` can create the
///      same core first and make it revert; the operator then finalizes under another deployment id.
///      Such a core is bound to nothing and holds nothing, and only the records here and
///      `StackCreated` say which stacks this factory built.
///
///      THE RECORDS ARE NOT THE PERMISSIONS. A status here says what this factory last did. The vault's
///      administrator can change permissions directly. A function the vault lets anyone call stays
///      callable by a revoked engine. {isEngineReady} reads role permissions on the engine's modules;
///      a separate account-admission policy, if any, must be checked by the deployment service.
/// The factory's wiring never changes.
/// @custom:invariant address(registry) != address(0) && address(authorizer) != address(0)
/// @custom:invariant address(earnFactory) != address(0) && forwarderOwner != address(0)
/// Mutating entry points are nonReentrant through the transient `_entered` flag.
/// @custom:reentrancy-guard _entered
contract VedaStackFactory {
    enum EngineStatus {
        None,
        /// Deployed by this factory and owned by it; bound to nothing and authorized for nothing.
        Pending,
        /// Bound and authorized; a migration candidate can be here before the EarnVault selects it.
        Active,
        Revoked,
        /// Deployed and never bound, then set aside for good: it can no longer be finalized.
        Discarded
    }

    enum ForwarderStatus {
        None,
        Active,
        Revoked
    }

    /// @notice Deployment-fixed wiring. See the matching immutables.
    struct Config {
        IVedaVaultRegistry registry;
        IVedaStackAuthorizer authorizer;
        EarnFactory earnFactory;
        bytes32 earnFactoryCodeHash;
        VedaEngineDeployer engineDeployer;
        bytes32 engineDeployerCodeHash;
        VedaForwardingSolverDeployer forwarderDeployer;
        bytes32 forwarderDeployerCodeHash;
        address forwarderOwner;
        bool forwarderOwnerIsSteward;
        /// @dev The steward's code hash when `forwarderOwnerIsSteward`, and zero otherwise.
        bytes32 forwarderStewardCodeHash;
        address forwarderTreasury;
        address operator;
    }

    /// @notice The engine's own settings; the vault's registry supplies everything else it is built with.
    struct EngineParams {
        string name;
        string symbol;
        uint64 maxRateAge;
    }

    struct StackRecord {
        address earnVault;
        uint64 createdAtBlock;
        EngineStatus status;
        address earnShare;
        address earnFees;
        /// @dev The forwarding solver built with the stack; zero when the vault had no Queue then.
        address forwarder;
        address creator;
    }

    struct ForwarderRecord {
        address engine;
        ForwarderStatus status;
    }

    /// @notice The vault's registry: its modules, and who administers the vault.
    IVedaVaultRegistry public immutable registry;
    /// @notice The vault's role granter: what admits this factory's engines and forwarding solvers.
    IVedaStackAuthorizer public immutable authorizer;
    /// @notice The canonical core factory, pinned by address and by the code hash named at construction.
    EarnFactory public immutable earnFactory;
    bytes32 public immutable earnFactoryCodeHash;
    /// @notice The engine deployer, pinned the same way: every engine comes from this code.
    VedaEngineDeployer public immutable engineDeployer;
    bytes32 public immutable engineDeployerCodeHash;
    /// @notice The forwarder deployer, pinned the same way.
    VedaForwardingSolverDeployer public immutable forwarderDeployer;
    bytes32 public immutable forwarderDeployerCodeHash;
    /// @notice Owner of every forwarding solver built here: it allowlists the solvers that may trigger.
    address public immutable forwarderOwner;
    /// @notice Whether {forwarderOwner} is a {VedaForwarderSteward}, which approves the vault's solvers
    ///         on each forwarding solver as it is built. Otherwise a new forwarding solver settles
    ///         nothing until its owner approves a solver on it.
    bool public immutable forwarderOwnerIsSteward;
    /// @notice The steward's code hash named at construction, pinned like the deployers'. Zero when
    ///         {forwarderOwner} is not a steward.
    bytes32 public immutable forwarderStewardCodeHash;
    /// @notice Where every forwarding solver built here sends rescued surplus.
    address public immutable forwarderTreasury;

    /// @notice The only account that builds stacks.
    address public operator;
    /// @notice While set, no engine, stack or forwarding solver is built, and none is authorized
    ///         except by the administrator reinstating one that was revoked.
    bool public registrationsPaused;
    /// @notice While set, no engine is deployed and no new stack is finalized. Forwarding solvers are
    ///         still built for the stacks this factory already has, so they can follow a publication,
    ///         and a migration candidate deployed before closing can still be finalized.
    bool public closedToNewStacks;
    /// @notice When nonzero, the only `core.owner` a new stack may be built for, and the only
    ///         EarnVault operator a migration candidate is finalized for. Zero leaves the choice to
    ///         the operator. Set by the vault's administrator ({setRequiredStackOwner}).
    /// @dev Declared after the flags above so that they stay in the operator's slot, which every
    ///      operator call reads. Checked when a stack is built and never afterwards: a stack's owner
    ///      can still hand its EarnVault and its engine on later, and this contract has no say in that.
    address public requiredStackOwner;

    /// @notice The engine built for each job id; zero when no build under that id has landed. A job id
    ///         builds one engine, so a build that is sent twice lands once.
    mapping(bytes32 jobId => address engine) public engineOf;
    /// @notice The existing EarnVault an engine was built to replace. Zero marks an ordinary new stack.
    mapping(address engine => address earnVault) public migrationTargetOf;
    mapping(address engine => StackRecord) private _stacks;
    mapping(address forwarder => ForwarderRecord) private _forwarders;
    address[] private _engines;

    bool private transient _entered;

    event EngineDeployed(address indexed engine, address indexed creator, bytes32 indexed jobId);
    event MigrationEngineDeployed(address indexed engine, address indexed earnVault);
    event MigrationEnginePrepared(
        address indexed engine, address indexed earnVault, address indexed oldEngine, address forwarder, address owner
    );
    event EngineDiscarded(address indexed engine, address indexed by);
    event StackCreated(
        address indexed engine,
        address indexed earnVault,
        address indexed earnShare,
        address earnFees,
        address forwarder,
        address owner,
        address creator
    );
    event ForwarderDeployed(address indexed forwarder, address indexed engine, address queue, address solver);
    event EngineAuthorizationChanged(address indexed engine, bool authorized, address indexed by);
    event ForwarderAuthorizationChanged(address indexed forwarder, bool authorized, address indexed by);
    event RegistrationsPauseChanged(bool paused, address indexed by);
    event ClosedToNewStacksChanged(bool closed, address indexed by);
    event OperatorChanged(address indexed oldOperator, address indexed newOperator);
    event RequiredStackOwnerChanged(address indexed oldOwner, address indexed newOwner, address indexed by);
    event TransferPolicyCreated(uint64 indexed policyId, address indexed admin);

    error AmbiguousTransferPolicy(uint64 transferPolicyId, address newPolicyAdmin);
    error AuthorizerNotBound();
    error CandidateOperatorReplaced(address engine, address creator, address operator);
    error CodeHashMismatch(address account, bytes32 expected, bytes32 actual);
    error EmptyJobId();
    error EngineMustBeUnset(address engine);
    error EngineNotActive(address engine);
    error EngineNotPending(address engine);
    error EngineNotRevoked(address engine);
    error EnginePeripheryStale(address engine, uint64 engineVersion, uint64 publishedVersion);
    error FactoryCannotBeOwner();
    error FactoryClosedToNewStacks();
    error ForwarderNotActive(address forwarder);
    error ForwarderNotSeeded(address forwarder);
    error ForwarderNotRevoked(address forwarder);
    error InvalidEngineDeployment(address engine);
    error InvalidMigrationTarget(address earnVault);
    error InvalidMigrationSource(address earnVault, address engine);
    error MigrationAssetMismatch(address earnVault, address expected, address actual);
    error MigrationDisabled(address earnVault);
    error MigrationOwnerStale(address engine, address engineOwner, address earnVaultOperator);
    error MigrationTargetMissing(address engine);
    error MigrationTargetReserved(address engine, address earnVault);
    error NotEarnVaultOperator(address caller, address expected);
    error InvalidFactoryWiring(address account);
    error InvalidForwarderDeployment(address forwarder);
    error InvalidTransferPolicyAdmin(address admin);
    error JobAlreadyBuilt(bytes32 jobId, address engine);
    error NotAuthorizedOnVeda(address account, address target, bytes4 functionSig);
    error NotOperator(address caller);
    error NotPauser(address caller);
    error NotVaultAdmin(address caller);
    error OpenTransferPolicy(uint64 transferPolicyId);
    error QueueUnavailable();
    error ReentrantCall();
    error RegistrationsPaused();
    error StackOwnerNotAllowed(address owner, address required);
    error TransferPolicyNotWhitelist(uint64 transferPolicyId);
    error UnexpectedEarnVaultEngine(address earnVault, address expected, address actual);
    error ZeroAddress();

    modifier nonReentrant() {
        if (_entered) revert ReentrantCall();
        _entered = true;
        _;
        _entered = false;
    }

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator(msg.sender);
        if (registrationsPaused) revert RegistrationsPaused();
        _;
    }

    modifier onlyVaultAdmin() {
        if (!registry.isVaultAdmin(msg.sender)) revert NotVaultAdmin(msg.sender);
        _;
    }

    /// @dev The vault's administrator, or an account the BoringVault's authority lets call this function
    ///      here. Pausing and revoking only ever reduce what this factory and its stacks can do.
    modifier onlyPauser() {
        if (!registry.isVaultAdmin(msg.sender)) {
            address authority = IAuth(address(registry.vault())).authority();
            if (authority.code.length == 0 || !IAuthority(authority).canCall(msg.sender, address(this), msg.sig)) {
                revert NotPauser(msg.sender);
            }
        }
        _;
    }

    constructor(Config memory config) {
        if (
            address(config.registry) == address(0) || address(config.authorizer) == address(0)
                || address(config.earnFactory) == address(0) || address(config.engineDeployer) == address(0)
                || address(config.forwarderDeployer) == address(0) || config.forwarderOwner == address(0)
                || config.forwarderTreasury == address(0) || config.operator == address(0)
        ) revert ZeroAddress();
        _requireCode(address(config.registry));
        _requireCode(address(config.authorizer));
        if (config.forwarderOwnerIsSteward) {
            // A contract that only answers {seed} would leave every forwarder with no approved solver
            // and an owner that can never approve one, so the steward is pinned by code hash too.
            _requireCodeHash(config.forwarderOwner, config.forwarderStewardCodeHash);
            // A steward cannot move tokens it holds, so surplus rescued to it would be stranded.
            if (config.forwarderTreasury == config.forwarderOwner) {
                revert InvalidFactoryWiring(config.forwarderTreasury);
            }
        } else if (config.forwarderStewardCodeHash != bytes32(0)) {
            revert InvalidFactoryWiring(config.forwarderOwner);
        }
        // Each pinned contract is named by address and by the code hash its deployer states. Both come
        // from the same config, so these checks catch a hash that does not belong to its address and
        // enforce nothing else: the stored hashes record what was pinned, for a reviewer to compare
        // with the release's hashes before the administrator names this factory. A steward's hash
        // says nothing about its owner or its solver list, which are read from the steward itself.
        _requireCodeHash(address(config.earnFactory), config.earnFactoryCodeHash);
        _requireCodeHash(address(config.engineDeployer), config.engineDeployerCodeHash);
        _requireCodeHash(address(config.forwarderDeployer), config.forwarderDeployerCodeHash);

        registry = config.registry;
        authorizer = config.authorizer;
        earnFactory = config.earnFactory;
        earnFactoryCodeHash = config.earnFactoryCodeHash;
        engineDeployer = config.engineDeployer;
        engineDeployerCodeHash = config.engineDeployerCodeHash;
        forwarderDeployer = config.forwarderDeployer;
        forwarderDeployerCodeHash = config.forwarderDeployerCodeHash;
        forwarderOwner = config.forwarderOwner;
        forwarderOwnerIsSteward = config.forwarderOwnerIsSteward;
        forwarderStewardCodeHash = config.forwarderStewardCodeHash;
        forwarderTreasury = config.forwarderTreasury;
        operator = config.operator;
        emit OperatorChanged(address(0), config.operator);
    }

    // ------------------------------------------------------------------
    // Operator: build stacks
    // ------------------------------------------------------------------

    /// @notice Builds a whole stack in one call and hands it to `core.owner`.
    /// @param jobId The caller's own nonzero id for this build. It builds one engine: a second call
    ///        under the same id reverts, and {engineOf} says which engine the first one built. The id
    ///        commits to no settings, so a caller told its job was already built checks that engine's
    ///        settings and stack owner before adopting it. It is separate from `core.deploymentId`,
    ///        which may have to change when a finalize is retried, and from any other factory's ids.
    /// @param engineParams The engine's name, symbol and rate age bound; EarnShare takes its name from them.
    /// @param core The canonical `EarnFactory` parameters. `core.engine` must be zero: this factory
    ///        supplies the engine. `core.owner` becomes the EarnVault's operator and the engine's owner.
    /// @param newTransferPolicyAdmin Zero to use `core.transferPolicyId` as given: it must then name an
    ///        existing TIP-403 whitelist that has an administrator other than this contract. Nonzero to
    ///        create a new TIP-403 whitelist administered by that address and attach it;
    ///        `core.transferPolicyId` must then be zero. One of the two is required: a stack with no
    ///        transfer restriction is refused (`OpenTransferPolicy`).
    function createStack(
        bytes32 jobId,
        EngineParams calldata engineParams,
        EarnFactory.DeployParams calldata core,
        address newTransferPolicyAdmin
    ) external onlyOperator nonReentrant returns (address engine, address earnVault, address earnShare) {
        engine = _deployEngine(jobId, engineParams);
        (earnVault, earnShare) = _finalizeStack(engine, core, newTransferPolicyAdmin);
    }

    /// @notice First half of a stack built in two transactions: deploys the engine, owned by this
    ///         factory, bound to nothing and authorized for nothing until {finalizeStack}.
    /// @dev `jobId` as in {createStack}. {finalizeStack} is safe to send twice by itself: it accepts
    ///      a pending engine once. The engine is built on the tuple published now and
    ///      {finalizeStack} refuses it once the vault has published another.
    function deployEngine(bytes32 jobId, EngineParams calldata engineParams)
        external
        onlyOperator
        nonReentrant
        returns (address engine)
    {
        engine = _deployEngine(jobId, engineParams);
    }

    /// @notice Builds an inert replacement Engine for one existing EarnVault. Its current operator
    ///         must later finalize it before this factory grants any vault role.
    function deployMigrationEngine(bytes32 jobId, EngineParams calldata engineParams, address earnVault)
        external
        onlyOperator
        nonReentrant
        returns (address engine)
    {
        _migrationOperator(earnVault);
        engine = _deployEngine(jobId, engineParams);
        migrationTargetOf[engine] = earnVault;
        emit MigrationEngineDeployed(engine, earnVault);
    }

    /// @notice Second half: builds the rest of the stack around an engine from {deployEngine}.
    /// @dev Parameters as in {createStack}. Only the operator that deployed the engine finishes it:
    ///      one left pending by an operator that has since been replaced is refused
    ///      (`CandidateOperatorReplaced`), because its deployer chose its name, symbol and rate age
    ///      bound. Its job id stays used, so the new operator builds under another id.
    function finalizeStack(address engine, EarnFactory.DeployParams calldata core, address newTransferPolicyAdmin)
        external
        onlyOperator
        nonReentrant
        returns (address earnVault, address earnShare)
    {
        (earnVault, earnShare) = _finalizeStack(engine, core, newTransferPolicyAdmin);
    }

    /// @notice Prepares an Engine for a later whole-pool migration. Only the existing EarnVault's
    ///         current operator chooses to bind and authorize the committed candidate. No funds move.
    /// @dev Stopped by a pause and not by {closedToNewStacks}: a closed factory deploys no further
    ///      candidate, and one it deployed before closing is the EarnVault operator's to finish. A
    ///      pauser can still set such a candidate aside with {discardEngine}.
    ///
    ///      The caller is whoever the target reports as its operator, and the target is whatever
    ///      contract the deploying operator named. So this call is bounded as the operator's own
    ///      calls are: a candidate deployed by an operator that has since been replaced is never
    ///      finalized, the target's operator must be {requiredStackOwner} when one is set, a
    ///      target whose current engine this factory has revoked gets no candidate, and neither does
    ///      one whose EarnShare carries no administered whitelist.
    function finalizeMigrationEngine(address engine) external nonReentrant returns (address forwarder) {
        if (registrationsPaused) revert RegistrationsPaused();
        StackRecord storage record = _stacks[engine];
        if (record.status != EngineStatus.Pending) revert EngineNotPending(engine);
        address earnVault = migrationTargetOf[engine];
        if (earnVault == address(0)) revert MigrationTargetMissing(engine);
        address creator = record.creator;
        if (creator != operator) revert CandidateOperatorReplaced(engine, creator, operator);
        (address owner, address oldEngine) = _migrationOperator(earnVault);
        if (msg.sender != owner) revert NotEarnVaultOperator(msg.sender, owner);
        address required = requiredStackOwner;
        if (required != address(0) && owner != required) revert StackOwnerNotAllowed(owner, required);
        _requireAuthorizerBound();

        VedaEngine candidate = VedaEngine(engine);
        if (
            candidate.owner() != address(this) || candidate.earnVault() != address(0)
                || address(candidate.peripheryRegistry()) != address(registry)
        ) revert InvalidEngineDeployment(engine);
        uint64 engineVersion = candidate.peripheryVersion();
        uint64 publishedVersion = registry.version();
        if (engineVersion != publishedVersion) revert EnginePeripheryStale(engine, engineVersion, publishedVersion);

        record.status = EngineStatus.Active;
        forwarder = _deployForwarder(engine);
        if (forwarder != address(0)) candidate.setAuthorizedForwarder(forwarder, true);
        candidate.initializeEarnVault(earnVault, owner);
        record.earnVault = earnVault;
        record.createdAtBlock = uint64(block.number);
        record.forwarder = forwarder;
        _authorizeEngine(engine);
        if (forwarder != address(0)) _authorizeForwarder(forwarder);
        emit MigrationEnginePrepared(engine, earnVault, oldEngine, forwarder, owner);
    }

    /// @notice Builds and authorizes a forwarding solver for an active engine against the vault's
    ///         published Queue, Teller and stock solver: for a stack built before the vault had a Queue,
    ///         or after a publication changed the Queue, its stock solver or the Teller, each of which a
    ///         forwarding solver fixes at construction.
    /// @dev The engine's owner must still authorize the returned forwarder on the engine itself; this
    ///      factory stopped being that owner when it bound the engine. The owner can do that in the
    ///      batch that activates the publication on the engine, so that the engine never files a
    ///      request nothing can settle. A forwarder is only ever built for the tuple published now, so
    ///      the modules a replaced Queue's open requests settle through must stay live until those
    ///      requests are closed. `stack(engine).forwarder` stays the one
    ///      built with the stack, so this call cannot rewrite a stack's record; `ForwarderDeployed` lists
    ///      every forwarder, and the engine's `authorizedForwarder` says which ones its owner admitted.
    function deployForwarder(address engine) external onlyOperator nonReentrant returns (address forwarder) {
        if (_stacks[engine].status != EngineStatus.Active) revert EngineNotActive(engine);
        _requireAuthorizerBound();
        forwarder = _deployForwarder(engine);
        if (forwarder == address(0)) revert QueueUnavailable();
        _authorizeForwarder(forwarder);
    }

    // ------------------------------------------------------------------
    // Pausers: reduce
    // ------------------------------------------------------------------

    /// @notice Takes an engine's role away. On role-gated modules, this stops new deposits, immediate
    ///         exits, queued requests and cancellations until the vault's administrator reinstates it.
    ///         Existing queued requests can still settle if the settlement path remains authorized.
    /// @dev Reverts if the RolesAuthority refuses the role change. A public module function remains
    ///      callable, and a separate Teller admission policy, if any, is not changed here.
    ///
    ///      It revokes this engine and no other. A stack can have more than one engine holding the
    ///      role: a prepared migration candidate, an engine its EarnVault migrated away from, or one
    ///      built by another factory the administrator named. An EarnVault's operator chooses its
    ///      engine, so the operator of a migratable stack can move an empty revoked stack onto one of
    ///      those. This contract therefore assumes that a stack's owner is the vault's
    ///      administrator, which {requiredStackOwner} fixes when a stack is built and when a
    ///      candidate is finalized: only the account that could reinstate a stack can then undo its
    ///      revocation. To stop a stack whose owner is someone else, revoke every engine and
    ///      candidate bound to its EarnVault, on every named factory.
    function revokeEngine(address engine) external onlyPauser nonReentrant {
        StackRecord storage record = _stacks[engine];
        if (record.status != EngineStatus.Active) revert EngineNotActive(engine);
        record.status = EngineStatus.Revoked;
        authorizer.setEngineAuthorized(engine, false);
        emit EngineAuthorizationChanged(engine, false, msg.sender);
    }

    /// @notice Takes a forwarding solver's role away, so it can no longer drive the stock solver.
    function revokeForwarder(address forwarder) external onlyPauser nonReentrant {
        ForwarderRecord storage record = _forwarders[forwarder];
        if (record.status != ForwarderStatus.Active) revert ForwarderNotActive(forwarder);
        record.status = ForwarderStatus.Revoked;
        authorizer.setForwarderAuthorized(forwarder, false);
        emit ForwarderAuthorizationChanged(forwarder, false, msg.sender);
    }

    /// @notice Stops every operator call, {deployForwarder} included, until the vault's administrator
    ///         resumes them. For incidents; a factory that only stops taking new stacks is closed with
    ///         {setClosedToNewStacks}.
    function pauseRegistrations() external onlyPauser {
        registrationsPaused = true;
        emit RegistrationsPauseChanged(true, msg.sender);
    }

    /// @notice Sets a pending engine aside for good, so that it can never be finalized: for an engine
    ///         deployed by an operator key that is no longer trusted. It is bound to nothing and
    ///         authorized for nothing, and its job id stays used.
    function discardEngine(address engine) external onlyPauser nonReentrant {
        StackRecord storage record = _stacks[engine];
        if (record.status != EngineStatus.Pending) revert EngineNotPending(engine);
        record.status = EngineStatus.Discarded;
        emit EngineDiscarded(engine, msg.sender);
    }

    // ------------------------------------------------------------------
    // Vault administrator: restore
    // ------------------------------------------------------------------

    /// @notice Gives a revoked engine its authorization back.
    /// @dev The granter restores the Engine role. The authority checks use the Teller and Queue that
    ///      this Engine currently uses, which can lag the registry's published tuple. A separate
    ///      account-admission policy, if any, must be handled independently.
    function reinstateEngine(address engine) external onlyVaultAdmin nonReentrant {
        StackRecord storage record = _stacks[engine];
        if (record.status != EngineStatus.Revoked) revert EngineNotRevoked(engine);
        _requireAuthorizerBound();
        record.status = EngineStatus.Active;
        _authorizeEngine(engine);
    }

    /// @notice Gives a revoked forwarding solver its authorization back.
    function reinstateForwarder(address forwarder) external onlyVaultAdmin nonReentrant {
        ForwarderRecord storage record = _forwarders[forwarder];
        if (record.status != ForwarderStatus.Revoked) revert ForwarderNotRevoked(forwarder);
        _requireAuthorizerBound();
        record.status = ForwarderStatus.Active;
        _authorizeForwarder(forwarder);
    }

    function resumeRegistrations() external onlyVaultAdmin {
        registrationsPaused = false;
        emit RegistrationsPauseChanged(false, msg.sender);
    }

    /// @notice Closes this factory to new stacks, or opens it again: for a factory a newer one has
    ///         replaced. While closed it deploys no engine and finalizes no new stack, an engine left
    ///         pending included, and still builds forwarding solvers for its existing stacks
    ///         ({deployForwarder}), which need one after the vault changes its Queue, stock solver or
    ///         Teller. A migration candidate deployed before closing can still be finalized by its
    ///         EarnVault's operator. Revoking, reinstating, discarding and pausing are unaffected.
    function setClosedToNewStacks(bool closed) external onlyVaultAdmin {
        closedToNewStacks = closed;
        emit ClosedToNewStacksChanged(closed, msg.sender);
    }

    /// @notice Fixes the owner every new stack must be built for, or lifts that with zero.
    /// @dev Bounds whom the operator key can make the owner of an engine that holds a role. It applies
    ///      to what is finalized from now on ({createStack}, {finalizeStack},
    ///      {finalizeMigrationEngine}) and to nothing already built. It does not stop a stack's owner
    ///      from transferring its EarnVault and engine later; such a stack then migrates through this
    ///      factory only while the administrator has pointed this at its new owner. It does not bound
    ///      a stack's fees, controls or transfer policy.
    function setRequiredStackOwner(address newOwner) external onlyVaultAdmin {
        // Neither factory can be a stack's owner, so either would make every build revert.
        if (newOwner == address(this) || newOwner == address(earnFactory)) revert FactoryCannotBeOwner();
        emit RequiredStackOwnerChanged(requiredStackOwner, newOwner, msg.sender);
        requiredStackOwner = newOwner;
    }

    /// @notice Replaces the operator, for example after a key rotation.
    function setOperator(address newOperator) external onlyVaultAdmin {
        if (newOperator == address(0)) revert ZeroAddress();
        emit OperatorChanged(operator, newOperator);
        operator = newOperator;
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @notice The record of the stack built around `engine`; a zero status means this factory did not
    ///         build it.
    function stack(address engine) external view returns (StackRecord memory) {
        return _stacks[engine];
    }

    /// @notice The engine a forwarding solver built here settles, and whether it is authorized.
    function forwarderRecord(address forwarder) external view returns (ForwarderRecord memory) {
        return _forwarders[forwarder];
    }

    /// @notice Engines this factory has deployed, pending ones included.
    function engineCount() external view returns (uint256) {
        return _engines.length;
    }

    function engineAt(uint256 index) external view returns (address) {
        return _engines[index];
    }

    /// @notice Whether the vault's administrator has named this factory on its granter. Stack-building
    ///         reverts while it has not.
    function isAuthorizerBound() public view returns (bool) {
        return authorizer.isFactory(address(this));
    }

    /// @notice Whether `engine` is an active stack with authority to call its Teller and Queue.
    /// @dev Read live, unlike a stack's status, which only says what this factory last did, and read
    ///      from the engine's own Teller and Queue, which are the registry's published ones only once
    ///      its owner has activated them. This checks authority only. It does not check a Teller's
    ///      account admission, pause state, deposit cap, or the EarnVault's controls.
    function isEngineReady(address engine) external view returns (bool) {
        if (_stacks[engine].status != EngineStatus.Active) return false;
        (address target,) = _firstRefusedCall(engine);
        return target == address(0);
    }

    /// @notice Whether the Engine has authority for either Teller bulk function, regardless of its
    ///         factory status. False for an address this factory did not deploy.
    /// @dev Checks the Teller's authority, not account admission or operational availability.
    ///      Use it after {revokeEngine} to find any remaining authority to call the Teller.
    function canEngineUseTeller(address engine) external view returns (bool) {
        if (_stacks[engine].status == EngineStatus.None) return false;
        address teller = address(VedaEngine(engine).teller());
        return _canCall(engine, teller, ITeller.bulkDeposit.selector)
            || _canCall(engine, teller, ITeller.bulkWithdraw.selector);
    }

    /// @notice Whether the wiring and permissions a queued exit needs are in place for `forwarder` and
    ///         `solver`: it is an active forwarding solver of this factory, fixed to the Queue and
    ///         Teller its engine uses now and, once the engine is on the published tuple, to the
    ///         published stock solver, admitted by its engine, allowed on its stock solver, and has
    ///         `solver` approved; and the stock solver is allowed to solve on that Queue, to be called
    ///         back by it, and to redeem on that Teller.
    /// @dev Read live. The queued path is a backup that may go unused for a long time, so this is how
    ///      to learn that it is miswired before it is needed. True does not mean a settlement would
    ///      succeed: it does not cover a pause, account admission, liquidity, a deficit nobody funds,
    ///      the base asset's transfer policy, or a request's maturity and deadline. A function a
    ///      module's authority has made public also reads as allowed. False does not mean broken for a
    ///      forwarder fixed to a replaced Queue that still has open requests.
    function isForwarderReady(address forwarder, address solver) external view returns (bool) {
        ForwarderRecord memory record = _forwarders[forwarder];
        if (record.status != ForwarderStatus.Active) return false;
        VedaForwardingSolver built = VedaForwardingSolver(forwarder);
        VedaEngine engine = VedaEngine(record.engine);
        address queue = address(engine.queue());
        address teller = address(engine.teller());
        address stockSolver = address(built.boringSolver());
        if (queue == address(0) || address(built.queue()) != queue || built.teller() != teller) return false;
        // The registry names the stock solver of the published Queue only.
        if (engine.peripheryVersion() == registry.version() && stockSolver != address(registry.solver())) {
            return false;
        }
        if (!engine.authorizedForwarder(forwarder) || !built.isAuthorizedSolver(solver)) return false;
        if (!_canCall(forwarder, stockSolver, IBoringSolver.boringRedeemSolve.selector)) return false;
        // The stock solver's own part of a settlement: it solves on the Queue, the Queue calls it
        // back, and it redeems the vault's shares on the Teller.
        if (!_canCall(stockSolver, queue, IBoringSettlement.solveOnChainWithdraws.selector)) return false;
        if (!_canCall(queue, stockSolver, IBoringSettlement.boringSolve.selector)) return false;
        return _canCall(stockSolver, teller, ITeller.bulkWithdraw.selector);
    }

    /// @notice Reverts unless `engine` is a migration candidate this factory prepared and has not
    ///         revoked, allowed on its Teller and Queue, whose owner is its EarnVault's current
    ///         operator.
    /// @dev For the EarnVault operator's batch, immediately before `migrateEngine`, whenever
    ///      {finalizeMigrationEngine} was an earlier transaction. A candidate goes to the operator who
    ///      finalizes it, an EarnVault's operator can change afterwards, and `migrateEngine` does not
    ///      look at the engine's owner: without this check a new operator could move the pool into
    ///      an engine the former operator still administers. It compares the two seats and nothing
    ///      else the former operator may have set on the engine, such as its forwarder list: an
    ///      operator who did not finalize a candidate itself prepares another instead of taking it over.
    function assertMigrationCurrent(address engine) external view {
        address earnVault = migrationTargetOf[engine];
        if (earnVault == address(0)) revert MigrationTargetMissing(engine);
        if (_stacks[engine].status != EngineStatus.Active) revert EngineNotActive(engine);
        (address target, bytes4 functionSig) = _firstRefusedCall(engine);
        if (target != address(0)) revert NotAuthorizedOnVeda(engine, target, functionSig);
        address engineOwner = VedaEngine(engine).owner();
        address earnVaultOperator = IEarnVault(earnVault).operator();
        if (engineOwner != earnVaultOperator) revert MigrationOwnerStale(engine, engineOwner, earnVaultOperator);
    }

    // ------------------------------------------------------------------
    // Internal
    // ------------------------------------------------------------------

    function _deployEngine(bytes32 jobId, EngineParams calldata engineParams) private returns (address engine) {
        _requireOpenToNewStacks();
        _requireAuthorizerBound();
        if (jobId == bytes32(0)) revert EmptyJobId();
        address built = engineOf[jobId];
        if (built != address(0)) revert JobAlreadyBuilt(jobId, built);
        engine = engineDeployer.deploy(
            IVedaPeripheryRegistry(address(registry)),
            address(this),
            engineParams.maxRateAge,
            engineParams.name,
            engineParams.symbol
        );
        // The pinned deployer always returns a fresh engine wired like this; a mismatch means the
        // deployer is not the one this factory was meant to pin, and nothing is recorded.
        if (
            engine.code.length == 0 || _stacks[engine].status != EngineStatus.None
                || address(VedaEngine(engine).peripheryRegistry()) != address(registry)
                || VedaEngine(engine).owner() != address(this) || VedaEngine(engine).earnVault() != address(0)
        ) revert InvalidEngineDeployment(engine);

        StackRecord storage record = _stacks[engine];
        record.status = EngineStatus.Pending;
        record.creator = msg.sender;
        engineOf[jobId] = engine;
        _engines.push(engine);
        emit EngineDeployed(engine, msg.sender, jobId);
    }

    function _finalizeStack(address engine, EarnFactory.DeployParams calldata core, address newTransferPolicyAdmin)
        private
        returns (address earnVault, address earnShare)
    {
        _requireOpenToNewStacks();
        StackRecord storage record = _stacks[engine];
        if (record.status != EngineStatus.Pending) revert EngineNotPending(engine);
        address reservedTarget = migrationTargetOf[engine];
        if (reservedTarget != address(0)) revert MigrationTargetReserved(engine, reservedTarget);
        // An engine fixed its name, symbol and rate age bound when it was deployed, and its deployer
        // chose them. One left pending by an operator that has since been replaced is never finished,
        // as for a migration candidate; the caller is the current operator, so this also means the
        // record's creator stays the account that deployed the engine.
        address creator = record.creator;
        if (creator != operator) revert CandidateOperatorReplaced(engine, creator, operator);
        if (core.engine != address(0)) revert EngineMustBeUnset(core.engine);
        // An engine left with this factory as its owner could never be administered.
        if (core.owner == address(this)) revert FactoryCannotBeOwner();
        address required = requiredStackOwner;
        if (required != address(0) && core.owner != required) revert StackOwnerNotAllowed(core.owner, required);
        _requireAuthorizerBound();
        // An engine fixed its Teller, Queue and Accountant when it was deployed, and only its final
        // owner could move it. One the vault has published past is never bound.
        uint64 engineVersion = VedaEngine(engine).peripheryVersion();
        uint64 publishedVersion = registry.version();
        if (engineVersion != publishedVersion) revert EnginePeripheryStale(engine, engineVersion, publishedVersion);
        record.status = EngineStatus.Active;

        EarnFactory.DeployParams memory params = core;
        params.engine = engine;
        if (newTransferPolicyAdmin != address(0)) {
            if (core.transferPolicyId != 0) {
                revert AmbiguousTransferPolicy(core.transferPolicyId, newTransferPolicyAdmin);
            }
            // This contract cannot administer a policy, so a policy it administered would be frozen empty.
            if (newTransferPolicyAdmin == address(this)) revert InvalidTransferPolicyAdmin(newTransferPolicyAdmin);
            params.transferPolicyId = ITIP403PolicyCreator(TIP403_REGISTRY_ADDRESS)
                .createPolicy(newTransferPolicyAdmin, WHITELIST_POLICY_TYPE);
            emit TransferPolicyCreated(params.transferPolicyId, newTransferPolicyAdmin);
        } else {
            _requireAdministeredWhitelist(core.transferPolicyId);
        }

        // The canonical core, around this engine and no other.
        EarnVault earnVault_;
        EarnFees earnFees_;
        (earnShare, earnVault_, earnFees_) = earnFactory.deploy(params);
        earnVault = address(earnVault_);
        address boundEngine = IEarnVault(earnVault).engine();
        if (boundEngine != engine) revert UnexpectedEarnVaultEngine(earnVault, engine, boundEngine);

        // While this factory still owns the engine: trust the forwarder, bind the EarnVault the
        // canonical factory just produced, and hand the engine to its final owner in the same call.
        address forwarder = _deployForwarder(engine);
        if (forwarder != address(0)) VedaEngine(engine).setAuthorizedForwarder(forwarder, true);
        VedaEngine(engine).initializeEarnVault(earnVault, core.owner);

        record.earnVault = earnVault;
        record.createdAtBlock = uint64(block.number);
        record.earnShare = earnShare;
        record.earnFees = address(earnFees_);
        record.forwarder = forwarder;

        _authorizeEngine(engine);
        if (forwarder != address(0)) _authorizeForwarder(forwarder);
        emit StackCreated(engine, earnVault, earnShare, address(earnFees_), forwarder, core.owner, msg.sender);
    }

    /// @dev Checks live target state at both deployment and finalization. The source Engine's
    ///      reciprocal binding prevents an unrelated EarnVault from claiming its position.
    function _migrationOperator(address earnVault) private view returns (address owner, address oldEngine) {
        if (earnVault.code.length == 0) revert InvalidMigrationTarget(earnVault);
        IEarnVault target = IEarnVault(earnVault);
        if (target.engineMigrationMode() != EngineMigrationMode.OperatorEnabled) revert MigrationDisabled(earnVault);
        address expectedAsset = registry.baseAsset();
        address actualAsset = target.asset();
        if (actualAsset != expectedAsset) revert MigrationAssetMismatch(earnVault, expectedAsset, actualAsset);
        oldEngine = target.engine();
        if (oldEngine.code.length == 0 || IEarnEngine(oldEngine).earnVault() != earnVault) {
            revert InvalidMigrationSource(earnVault, oldEngine);
        }
        // A stack whose current engine this factory revoked gets no replacement here until the
        // administrator reinstates it. This reads the engine the target names now, in this factory's
        // own records: see {revokeEngine} for what that leaves to the stack's owner.
        if (_stacks[oldEngine].status == EngineStatus.Revoked) revert EngineNotActive(oldEngine);
        owner = target.operator();
        if (owner == address(0) || owner == address(this)) revert InvalidMigrationTarget(earnVault);
        // A stack brought in from elsewhere is held to the rule for a new one. An EarnShare's policy
        // is fixed when its core is built, so a stack built open is never brought in.
        _requireAdministeredWhitelist(ITIP20PolicyAccess(target.earnShare()).transferPolicyId());
    }

    /// @dev Reverts unless `policyId` is an existing TIP-403 whitelist with an administrator that can
    ///      act. Zero asks the core factory for no restriction and policy 1 always allows, so both
    ///      are open. A list with no administrator, or with this contract as its administrator,
    ///      could never have an account added or removed.
    function _requireAdministeredWhitelist(uint64 policyId) private view {
        if (policyId <= ALWAYS_ALLOW_POLICY_ID) revert OpenTransferPolicy(policyId);
        ITIP403Registry tip403 = ITIP403Registry(TIP403_REGISTRY_ADDRESS);
        if (!tip403.policyExists(policyId)) revert TransferPolicyNotWhitelist(policyId);
        (uint8 policyType, address administrator) = tip403.policyData(policyId);
        if (policyType != WHITELIST_POLICY_TYPE) revert TransferPolicyNotWhitelist(policyId);
        if (administrator == address(0) || administrator == address(this)) {
            revert InvalidTransferPolicyAdmin(administrator);
        }
    }

    /// @dev Builds a forwarding solver for `engine` against the published Queue, Teller and stock
    ///      solver and records it, or returns zero when the vault is immediate-only.
    function _deployForwarder(address engine) private returns (address forwarder) {
        IBoringQueue queue = registry.queue();
        if (address(queue) == address(0)) return address(0);
        IBoringSolver solver = registry.solver();
        address teller = address(registry.teller());
        forwarder = forwarderDeployer.deploy(solver, queue, teller, engine, forwarderOwner, forwarderTreasury);
        // The pinned deployer always returns a fresh forwarding solver wired like this.
        if (forwarder.code.length == 0 || _forwarders[forwarder].status != ForwarderStatus.None) {
            revert InvalidForwarderDeployment(forwarder);
        }
        VedaForwardingSolver built = VedaForwardingSolver(forwarder);
        if (
            address(built.engine()) != engine || address(built.queue()) != address(queue)
                || address(built.boringSolver()) != address(solver) || built.teller() != teller
                || built.owner() != forwarderOwner || built.treasury() != forwarderTreasury
        ) revert InvalidForwarderDeployment(forwarder);
        _forwarders[forwarder] = ForwarderRecord({ engine: engine, status: ForwarderStatus.Active });
        // A steward approves the vault's solvers now, so the forwarder can settle from its first
        // request. A forwarder no listed solver could trigger is not built.
        if (forwarderOwnerIsSteward && IVedaForwarderSteward(forwarderOwner).seed(forwarder) == 0) {
            revert ForwarderNotSeeded(forwarder);
        }
        emit ForwarderDeployed(forwarder, engine, address(queue), address(solver));
    }

    /// @dev Has the granter admit an engine, then proves it worked on the modules the engine uses: the
    ///      engine must now be allowed by its authority on the Teller's bulk paths and, when it has
    ///      a Queue, on its request and cancellation functions. Account admission is separate.
    function _authorizeEngine(address engine) private {
        authorizer.setEngineAuthorized(engine, true);

        (address target, bytes4 functionSig) = _firstRefusedCall(engine);
        if (target != address(0)) revert NotAuthorizedOnVeda(engine, target, functionSig);
        emit EngineAuthorizationChanged(engine, true, msg.sender);
    }

    /// @dev The first of an engine's calls on its own Teller and Queue that the module's authority
    ///      refuses, or zero when it allows them all. A public function also appears allowed here;
    ///      deployment policy must verify which functions rely on a role.
    function _firstRefusedCall(address engine) private view returns (address target, bytes4 functionSig) {
        address teller = address(VedaEngine(engine).teller());
        if (!_canCall(engine, teller, ITeller.bulkDeposit.selector)) return (teller, ITeller.bulkDeposit.selector);
        if (!_canCall(engine, teller, ITeller.bulkWithdraw.selector)) return (teller, ITeller.bulkWithdraw.selector);
        address queue = address(VedaEngine(engine).queue());
        if (queue != address(0)) {
            if (!_canCall(engine, queue, IBoringQueue.requestOnChainWithdraw.selector)) {
                return (queue, IBoringQueue.requestOnChainWithdraw.selector);
            }
            if (!_canCall(engine, queue, IBoringQueue.cancelOnChainWithdrawUsingRequestId.selector)) {
                return (queue, IBoringQueue.cancelOnChainWithdrawUsingRequestId.selector);
            }
        }
    }

    /// @dev Authorizes a forwarding solver this factory built and proves it may drive its stock solver.
    function _authorizeForwarder(address forwarder) private {
        authorizer.setForwarderAuthorized(forwarder, true);
        _requireCanCall(
            forwarder, address(VedaForwardingSolver(forwarder).boringSolver()), IBoringSolver.boringRedeemSolve.selector
        );
        emit ForwarderAuthorizationChanged(forwarder, true, msg.sender);
    }

    function _requireCanCall(address account, address target, bytes4 functionSig) private view {
        if (!_canCall(account, target, functionSig)) revert NotAuthorizedOnVeda(account, target, functionSig);
    }

    function _canCall(address account, address target, bytes4 functionSig) private view returns (bool) {
        address authority = IAuth(target).authority();
        return authority.code.length != 0 && IAuthority(authority).canCall(account, target, functionSig);
    }

    function _requireAuthorizerBound() private view {
        if (!isAuthorizerBound()) revert AuthorizerNotBound();
    }

    /// @dev Checked where an engine is deployed and where a new stack is finalized, so that it holds
    ///      for every entry point that reaches either. {finalizeMigrationEngine} does not check it.
    function _requireOpenToNewStacks() private view {
        if (closedToNewStacks) revert FactoryClosedToNewStacks();
    }

    function _requireCode(address account) private view {
        if (account.code.length == 0) revert InvalidFactoryWiring(account);
    }

    function _requireCodeHash(address account, bytes32 expected) private view {
        _requireCode(account);
        bytes32 actual = account.codehash;
        if (actual != expected) revert CodeHashMismatch(account, expected, actual);
    }
}

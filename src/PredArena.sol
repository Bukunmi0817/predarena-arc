// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IERC20 {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

contract PredArena {

    uint256 public constant PLATFORM_FEE_BPS    = 500;
    uint256 public constant WITHDRAWAL_FEE_BPS  = 100;
    uint256 public constant DRAW_THRESHOLD_BPS  = 10;
    uint256 public constant BPS_DENOMINATOR     = 10_000;
    uint256 public constant ODDS_DECIMALS       = 1e4;
    uint256 public constant MAX_ODDS_MULTIPLIER = 10;

    enum Side   { None, CoinA, CoinB, Draw }
    enum Status { Pending, Live, Settled, Cancelled }

    struct Battle {
        uint256 id;
        string  coinA;
        string  coinB;
        string  league;
        string  duration;
        uint256 startTime;
        uint256 endTime;
        uint256 startPriceA;
        uint256 startPriceB;
        uint256 finalPriceA;
        uint256 finalPriceB;
        uint256 poolA;
        uint256 poolB;
        uint256 poolDraw;
        uint256 totalPool;
        Side    winner;
        Status  status;
    }

    struct Ticket {
        uint256 id;
        uint256 battleId;
        address player;
        Side    side;
        uint256 stake;
        uint256 guaranteedOdds;
        uint256 comboId;
        bool    claimed;
    }

    struct Combo {
        uint256   id;
        address   player;
        uint256   stake;
        uint256   comboOdds;
        uint256[] ticketIds;
        bool      settled;
        bool      won;
    }

    IERC20  public immutable usdc;
    address public admin;
    address public keeper;
    address public treasury;

    uint256 public nextBattleId = 1;
    uint256 public nextTicketId = 1;
    uint256 public nextComboId  = 1;

    mapping(uint256 => Battle)    public battles;
    mapping(uint256 => Ticket)    public tickets;
    mapping(uint256 => Combo)     public combos;
    mapping(address => uint256)   public balances;
    mapping(uint256 => uint256[]) public battleTickets;
    mapping(address => uint256[]) public playerCombos;

    event BattleCreated(uint256 indexed id, string coinA, string coinB, uint256 startTime, uint256 endTime);
    event BetPlaced(uint256 indexed ticketId, uint256 indexed battleId, address indexed player, Side side, uint256 stake, uint256 guaranteedOdds);
    event ComboPlaced(uint256 indexed comboId, address indexed player, uint256 stake, uint256 comboOdds, uint256[] ticketIds);
    event BattleSettled(uint256 indexed id, Side winner, uint256 finalPriceA, uint256 finalPriceB);
    event WinningsClaimed(address indexed player, uint256 amount);
    event Withdrawn(address indexed player, uint256 grossAmount, uint256 fee, uint256 netAmount);
    event Deposited(address indexed player, uint256 amount);

    modifier onlyAdmin()  { require(msg.sender == admin, "Not admin"); _; }
    modifier onlyKeeper() { require(msg.sender == keeper || msg.sender == admin, "Not keeper"); _; }

    constructor(address _usdc, address _treasury) {
        require(_usdc     != address(0), "Invalid USDC");
        require(_treasury != address(0), "Invalid treasury");
        usdc     = IERC20(_usdc);
        admin    = msg.sender;
        keeper   = msg.sender;
        treasury = _treasury;
    }

    function setKeeper(address _keeper)     external onlyAdmin { require(_keeper    != address(0)); keeper   = _keeper;   }
    function setTreasury(address _treasury) external onlyAdmin { require(_treasury  != address(0)); treasury = _treasury; }
    function transferAdmin(address _new)    external onlyAdmin { require(_new       != address(0)); admin    = _new;      }

    function createBattle(
        string calldata coinA,
        string calldata coinB,
        string calldata league,
        string calldata duration,
        uint256 startTime,
        uint256 endTime,
        uint256 startPriceA,
        uint256 startPriceB
    ) external onlyKeeper returns (uint256 battleId) {
        require(startTime < endTime,                 "Invalid time range");
        require(startPriceA > 0 && startPriceB > 0, "Invalid start prices");
        require(endTime > block.timestamp,           "Battle already ended");

        battleId = nextBattleId++;
        battles[battleId] = Battle({
            id: battleId, coinA: coinA, coinB: coinB, league: league, duration: duration,
            startTime: startTime, endTime: endTime,
            startPriceA: startPriceA, startPriceB: startPriceB,
            finalPriceA: 0, finalPriceB: 0,
            poolA: 0, poolB: 0, poolDraw: 0, totalPool: 0,
            winner: Side.None, status: Status.Live
        });

        emit BattleCreated(battleId, coinA, coinB, startTime, endTime);
    }

    function placeBet(
        uint256 battleId,
        Side    side,
        uint256 stake,
        uint256 guaranteedOdds
    ) external returns (uint256 ticketId) {
        Battle storage b = battles[battleId];
        require(b.id != 0,                                                             "Battle not found");
        require(b.status == Status.Live,                                               "Battle not live");
        require(block.timestamp < b.endTime,                                           "Battle ended");
        require(side == Side.CoinA || side == Side.CoinB || side == Side.Draw,        "Invalid side");
        require(stake > 0,                                                             "Stake must be > 0");
        require(guaranteedOdds >= ODDS_DECIMALS,                                       "Odds must be >= 1x");

        require(usdc.transferFrom(msg.sender, address(this), stake), "USDC transfer failed");

        if      (side == Side.CoinA) b.poolA    += stake;
        else if (side == Side.CoinB) b.poolB    += stake;
        else                         b.poolDraw += stake;
        b.totalPool += stake;

        ticketId = nextTicketId++;
        tickets[ticketId] = Ticket({
            id: ticketId, battleId: battleId, player: msg.sender,
            side: side, stake: stake, guaranteedOdds: guaranteedOdds,
            comboId: 0, claimed: false
        });
        battleTickets[battleId].push(ticketId);

        emit BetPlaced(ticketId, battleId, msg.sender, side, stake, guaranteedOdds);
    }

    function placeCombo(
        uint256[] calldata battleIds,
        Side[]    calldata sides,
        uint256[] calldata oddsArr,
        uint256 stake,
        uint256 totalComboOdds
    ) external returns (uint256 comboId) {
        require(battleIds.length > 1,               "Need >= 2 legs");
        require(battleIds.length == sides.length,   "Length mismatch");
        require(battleIds.length == oddsArr.length, "Length mismatch");
        require(stake > 0,                          "Stake must be > 0");

        uint256 computed = ODDS_DECIMALS;
        for (uint256 i = 0; i < oddsArr.length; i++) {
            computed = (computed * oddsArr[i]) / ODDS_DECIMALS;
        }
        require(computed == totalComboOdds, "Combo odds mismatch");

        require(usdc.transferFrom(msg.sender, address(this), stake), "USDC transfer failed");

        comboId = nextComboId++;
        uint256[] memory ticketIds = new uint256[](battleIds.length);

        for (uint256 i = 0; i < battleIds.length; i++) {
            Battle storage b = battles[battleIds[i]];
            require(b.id != 0 && b.status == Status.Live && block.timestamp < b.endTime, "Battle invalid");

            uint256 legStake = stake / battleIds.length;
            if      (sides[i] == Side.CoinA) b.poolA    += legStake;
            else if (sides[i] == Side.CoinB) b.poolB    += legStake;
            else                             b.poolDraw += legStake;
            b.totalPool += legStake;

            uint256 tid = nextTicketId++;
            tickets[tid] = Ticket({
                id: tid, battleId: battleIds[i], player: msg.sender,
                side: sides[i], stake: legStake, guaranteedOdds: oddsArr[i],
                comboId: comboId, claimed: false
            });
            battleTickets[battleIds[i]].push(tid);
            ticketIds[i] = tid;
        }

        combos[comboId] = Combo({
            id: comboId, player: msg.sender, stake: stake,
            comboOdds: totalComboOdds, ticketIds: ticketIds,
            settled: false, won: false
        });
        playerCombos[msg.sender].push(comboId);

        emit ComboPlaced(comboId, msg.sender, stake, totalComboOdds, ticketIds);
    }

    function settleBattle(
        uint256 battleId,
        uint256 finalPriceA,
        uint256 finalPriceB
    ) external onlyKeeper {
        Battle storage b = battles[battleId];
        require(b.id != 0,                           "Battle not found");
        require(b.status == Status.Live,              "Battle not live");
        require(block.timestamp >= b.endTime,         "Battle not ended yet");
        require(finalPriceA > 0 && finalPriceB > 0,  "Invalid prices");

        b.finalPriceA = finalPriceA;
        b.finalPriceB = finalPriceB;
        b.status      = Status.Settled;

        uint256 scale   = 1e8;
        int256 changeA  = (int256(finalPriceA) - int256(b.startPriceA)) * int256(scale) / int256(b.startPriceA);
        int256 changeB  = (int256(finalPriceB) - int256(b.startPriceB)) * int256(scale) / int256(b.startPriceB);
        int256 diff     = changeA - changeB;
        uint256 absDiff = diff >= 0 ? uint256(diff) : uint256(-diff);

        uint256 drawThreshold = (DRAW_THRESHOLD_BPS * scale) / BPS_DENOMINATOR;

        if      (absDiff <= drawThreshold) b.winner = Side.Draw;
        else if (changeA > changeB)        b.winner = Side.CoinA;
        else                               b.winner = Side.CoinB;

        uint256 totalPool   = b.totalPool;
        uint256 platformFee = (totalPool * PLATFORM_FEE_BPS) / BPS_DENOMINATOR;
        uint256 payoutPool  = totalPool - platformFee;

        if (platformFee > 0) balances[treasury] += platformFee;

        uint256 winningPool = _getPoolBySide(b, b.winner);
        uint256[] memory tids = battleTickets[battleId];

        if (winningPool == 0 || tids.length == 0) {
            balances[treasury] += payoutPool;
            emit BattleSettled(battleId, b.winner, finalPriceA, finalPriceB);
            return;
        }

        for (uint256 i = 0; i < tids.length; i++) {
            Ticket storage t = tickets[tids[i]];
            if (t.side != b.winner || t.claimed || t.comboId != 0) continue;

            uint256 parimutuel = (payoutPool * t.stake) / winningPool;
            uint256 cappedOdds = t.guaranteedOdds > MAX_ODDS_MULTIPLIER * ODDS_DECIMALS
                                   ? MAX_ODDS_MULTIPLIER * ODDS_DECIMALS
                                   : t.guaranteedOdds;
            uint256 guaranteed = (t.stake * cappedOdds) / ODDS_DECIMALS;
            uint256 payout     = parimutuel > guaranteed ? parimutuel : guaranteed;
            if (payout > totalPool) payout = totalPool;

            balances[t.player] += payout;
            t.claimed = true;
        }

        emit BattleSettled(battleId, b.winner, finalPriceA, finalPriceB);
    }

    function settleCombo(uint256 comboId) external {
        Combo storage c = combos[comboId];
        require(c.id != 0 && !c.settled, "Invalid or already settled");

        bool allWon = true;

        for (uint256 i = 0; i < c.ticketIds.length; i++) {
            Ticket  storage leg    = tickets[c.ticketIds[i]];
            Battle  storage battle = battles[leg.battleId];
            if (battle.status != Status.Settled) return;
            if (battle.winner != leg.side) { allWon = false; }
        }

        c.settled = true;

        if (allWon) {
            c.won = true;
            uint256 gross = (c.stake * c.comboOdds) / ODDS_DECIMALS;
            uint256 fee   = (gross * PLATFORM_FEE_BPS) / BPS_DENOMINATOR;
            uint256 net   = gross - fee;
            balances[c.player] += net;
            balances[treasury] += fee;
        }
    }

    function claimWinnings() external {
        uint256 amount = balances[msg.sender];
        require(amount > 0, "Nothing to claim");
        balances[msg.sender] = 0;
        require(usdc.transfer(msg.sender, amount), "Transfer failed");
        emit WinningsClaimed(msg.sender, amount);
    }

    function withdraw(uint256 amount) external {
        require(amount > 0 && balances[msg.sender] >= amount, "Invalid amount");
        uint256 fee = (amount * WITHDRAWAL_FEE_BPS) / BPS_DENOMINATOR;
        uint256 net = amount - fee;
        balances[msg.sender] -= amount;
        balances[treasury]   += fee;
        require(usdc.transfer(msg.sender, net), "Transfer failed");
        emit Withdrawn(msg.sender, amount, fee, net);
    }

    function deposit(uint256 amount) external {
        require(amount > 0, "Amount must be > 0");
        require(usdc.transferFrom(msg.sender, address(this), amount), "Transfer failed");
        balances[msg.sender] += amount;
        emit Deposited(msg.sender, amount);
    }

    function cancelBattle(uint256 battleId) external onlyAdmin {
        Battle storage b = battles[battleId];
        require(b.status == Status.Live, "Not live");
        b.status = Status.Cancelled;
        uint256[] memory tids = battleTickets[battleId];
        for (uint256 i = 0; i < tids.length; i++) {
            Ticket storage t = tickets[tids[i]];
            if (!t.claimed && t.comboId == 0) {
                balances[t.player] += t.stake;
                t.claimed = true;
            }
        }
    }

    function withdrawTreasury() external onlyAdmin {
        uint256 amount = balances[treasury];
        require(amount > 0, "No treasury balance");
        balances[treasury] = 0;
        require(usdc.transfer(treasury, amount), "Transfer failed");
    }

    function getBattle(uint256 id)         external view returns (Battle memory)    { return battles[id]; }
    function getTicket(uint256 id)         external view returns (Ticket memory)    { return tickets[id]; }
    function getCombo(uint256 id)          external view returns (Combo memory)     { return combos[id];  }
    function getBattleTickets(uint256 id)  external view returns (uint256[] memory) { return battleTickets[id]; }
    function getPlayerCombos(address p)    external view returns (uint256[] memory) { return playerCombos[p];   }
    function getBalance(address p)         external view returns (uint256)          { return balances[p]; }

    function _getPoolBySide(Battle storage b, Side side) internal view returns (uint256) {
        if (side == Side.CoinA) return b.poolA;
        if (side == Side.CoinB) return b.poolB;
        if (side == Side.Draw)  return b.poolDraw;
        return 0;
    }
}

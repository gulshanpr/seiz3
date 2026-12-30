// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {HyperCoreGateway} from "../remote/HyperCoreGateway.sol";

/// @notice First come, first served: who is paid next when the vault can't pay every queued LP yet. The line is
///         measured in shares. Each request takes the stretch right behind the one before it and keeps it until it is
///         paid, so asking again neither moves an LP's earlier requests nor passes anyone.
///         A request is paid at the share price it was made at, or at the current one if that is lower. As in Lido's
///         withdrawal queue, an LP in line still shares losses but no longer gains. Otherwise it could queue long before
///         it wants to leave, go on earning, and claim just before a loss shows.
/// @dev The caller holds the shares and knows how many are waiting; this only keeps the places and the prices. LPs claim
///      for themselves, so one who never does, or can't receive USDC, doesn't stop the line: the others are paid as soon
///      as there is enough for its part and theirs.
///      A linked library: the vault has no room for the code.
library WithdrawQueueLib {
    /// @notice A share price is what this many shares redeem for: enough of them that rounding it costs an LP nothing.
    uint256 internal constant PRICE_UNIT = 1e27;

    /// @dev How many requests one claim can finish. Without a limit, an LP with thousands of them could no longer fit
    ///      its claim in a transaction; with it, the next claim goes on from there. The caller must refuse requests
    ///      worth nothing: a claim that finished only those would have nothing to pay, revert, and never get past them.
    uint256 internal constant MAX_PER_CLAIM = 100;

    struct Request {
        uint256 start; // shares ahead of it in line, those already paid included
        uint256 shares; // still waiting
        uint256 price; // the share price when the LP asked
        uint64 askedAt;
        uint64 orders; // orders the vault had sent to HyperCore by then
    }

    struct Queue {
        uint256 end; // every share that ever joined; the next request starts here
        mapping(address => Request[]) requests; // an LP's own, oldest first
        mapping(address => uint256) next; // the first of them that isn't paid in full
    }

    /// @notice Put `shares` at the end of the line.
    /// @param price the share price now
    function join(Queue storage q, address lp, uint256 shares, uint256 price, HyperCoreGateway gateway) external {
        uint256 start = q.end;
        q.end = start + shares;
        q.requests[lp].push(Request(start, shares, price, uint64(block.timestamp), gateway.actionCount()));
    }

    /// @notice Take out what `lp` can be paid now, its oldest request first.
    /// @dev The money reaches as far down the line as the shares already paid plus those it can pay now. Reaching a
    ///      request doesn't set money aside for it: if there is less again before its LP claims, requests further back
    ///      that had been reached as well may be paid first. None is ever paid before the money has reached it.
    /// @param waiting every share in the queue
    /// @param funded how many shares the free USDC can pay for
    /// @param price the share price now
    /// @param gateway pays only requests from before its last snapshot: an LP may have asked because of a loss on
    ///        HyperCore that the share price didn't show yet. address(0) when there is nothing to wait for.
    /// @return paid how many of the LP's shares to pay, never more than `funded`
    /// @return assets what the LP gets for them, never more than they redeem for now
    function claim(
        Queue storage q,
        address lp,
        uint256 waiting,
        uint256 funded,
        uint256 price,
        HyperCoreGateway gateway
    ) external returns (uint256 paid, uint256 assets) {
        uint256 reach = q.end - waiting + funded;
        Request[] storage requests = q.requests[lp];
        uint256 i = q.next[lp];
        uint256 stop = Math.min(requests.length, i + MAX_PER_CLAIM);
        for (; i < stop; ++i) {
            Request storage r = requests[i];
            // the LP's later requests have to wait for a later snapshot still
            if (address(gateway) != address(0) && !gateway.shows(r.askedAt, r.orders)) break;
            uint256 part = Math.min(r.shares, Math.min(Math.saturatingSub(reach, r.start), funded - paid));
            paid += part;
            assets += part * Math.min(r.price, price);
            r.start += part;
            r.shares -= part;
            if (r.shares != 0) break;
        }
        q.next[lp] = i;
        assets /= PRICE_UNIT;
    }
}

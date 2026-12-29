// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice First come, first served: who is paid next when the vault can't pay every queued LP yet. The line is
///         measured in shares. Each request takes the stretch right behind the one before it and keeps it until it is
///         paid, so asking again neither moves an LP's earlier requests nor passes anyone.
/// @dev The caller holds the shares and knows how many are waiting; this only keeps the places. LPs claim for
///      themselves, so one who never does, or can't receive USDC, doesn't stop the line: the others are paid as soon
///      as there is enough for its part and theirs.
library WithdrawQueueLib {
    /// @dev How many requests one claim can finish. Without a limit, an LP with thousands of them could no longer fit
    ///      its claim in a transaction; with it, the next claim goes on from there. The caller must refuse requests
    ///      worth nothing: a claim that finished only those would have nothing to pay, revert, and never get past them.
    uint256 internal constant MAX_PER_CLAIM = 100;

    struct Request {
        uint256 start; // shares ahead of it in line, those already paid included
        uint256 shares; // still waiting
    }

    struct Queue {
        uint256 end; // every share that ever joined; the next request starts here
        mapping(address => Request[]) requests; // an LP's own, oldest first
        mapping(address => uint256) next; // the first of them that isn't paid in full
    }

    /// @notice Put `shares` at the end of the line.
    function join(Queue storage q, address lp, uint256 shares) internal {
        uint256 start = q.end;
        q.end = start + shares;
        q.requests[lp].push(Request(start, shares));
    }

    /// @notice Take out what `lp` can be paid now, its oldest request first.
    /// @dev The money reaches as far down the line as the shares already paid plus those it can pay now. Reaching a
    ///      request doesn't set money aside for it: if there is less again before its LP claims, requests further back
    ///      that had been reached as well may be paid first. None is ever paid before the money has reached it.
    /// @param waiting every share in the queue
    /// @param funded how many shares the free USDC can pay for
    /// @return paid how many of the LP's shares to pay, never more than `funded`
    function claim(Queue storage q, address lp, uint256 waiting, uint256 funded) internal returns (uint256 paid) {
        uint256 reach = q.end - waiting + funded;
        Request[] storage requests = q.requests[lp];
        uint256 i = q.next[lp];
        uint256 stop = Math.min(requests.length, i + MAX_PER_CLAIM);
        for (; i < stop; ++i) {
            Request storage r = requests[i];
            (uint256 start, uint256 shares) = (r.start, r.shares);
            uint256 part = Math.min(shares, Math.min(Math.saturatingSub(reach, start), funded - paid));
            paid += part;
            (r.start, r.shares) = (start + part, shares - part);
            if (part < shares) break;
        }
        q.next[lp] = i;
    }
}

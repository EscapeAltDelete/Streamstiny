import Foundation

enum ChatPollTests {
  static func run() throws {
    // Synthetic Destiny.gg chat-gui wire fixtures. No socket/account/real vote.
    let start = #"POLLSTART {"canvote":true,"myvote":-1,"weighted":true,"hidden":true,"start":"2020-05-01T10:00:00.125Z","now":"2020-05-01T10:00:04.125Z","time":30000,"question":"Snack?","options":["Apples","Pears"],"totals":[1,1],"totalvotes":2,"nick":"pollHost"}"#
    let receipt = Date()
    guard case .poll(var poll) = try ChatProtocol.decode(start) else { preconditionFailure("Decode ISO-8601 poll") }
    precondition((25...27).contains(poll.ends.timeIntervalSince(receipt)))
    precondition(poll.canVote && poll.myVote == 0 && poll.weighted && poll.hidden)
    precondition(poll.total == 2 && poll.totals == [0, 0] && !poll.showsResults)
    precondition(poll.choice(in: "02", at: receipt) == 2 && poll.choice(in: "+2", at: receipt) == nil)
    precondition(poll.choice(in: "3", at: receipt) == nil && poll.choice(in: "1", at: poll.ends) == nil)
    guard case .vote(let option, let quantity) = try ChatProtocol.decode(#"VOTECAST {"quantity":4}"#),
      case .voteCounted(let own) = try ChatProtocol.decode(#"VOTECOUNTED {"vote":"2"}"#),
      case .pollStop(let result) = try ChatProtocol.decode(#"POLLSTOP {"totals":[1,8],"totalvotes":9}"#)
    else { preconditionFailure("Decode a complete hidden poll") }
    precondition(option == nil)
    poll.recordVote(option: option, quantity: quantity)
    precondition(poll.total == 6 && poll.totals == [0, 0] && poll.share(for: 1) == 0)
    precondition(!poll.recordMyVote(3))
    precondition(poll.recordMyVote(own) && !poll.canVote && poll.myVote == 2)
    precondition(!poll.recordMyVote(own), "Duplicate acknowledgements must not notify twice")
    poll.closeVoting() // Timer elapsed before the websocket's final result.
    precondition(poll.ended && poll.winner == nil && !poll.showsResults)
    poll.finish(result)
    precondition(poll.completed && poll.showsResults && poll.winner == 1 && poll.total == 9)
    precondition(poll.totals == [1, 8] && Int((poll.share(for: 1) * 100).rounded()) == 89)
    poll.recordVote(option: 1, quantity: 3)
    precondition(poll.total == 9, "Don't change confirmed results")
    var hiddenWithoutResults = try parseStart(start)
    hiddenWithoutResults.finish(ChatPoll.Result(["totals": [1], "totalvotes": 3]))
    precondition(!hiddenWithoutResults.showsResults && hiddenWithoutResults.winner == nil && hiddenWithoutResults.total == 3)

    // Legacy timestamps, visible running counts and an empty stop frame.
    var visible = try parseStart(#"POLLSTART {"start":1600000000000,"now":1600000005000,"time":10000,"question":"Coffee?","options":["Yes","No"],"totals":[2,1],"canvote":true,"myvote":1}"#)
    precondition(visible.myVote == 1 && !visible.canVote && visible.total == 3 && visible.showsResults)
    guard case .vote(let choice, let weight) = try ChatProtocol.decode(#"VOTECAST {"vote":"2","quantity":"1"}"#),
      case .pollStop(let legacy) = try ChatProtocol.decode("POLLSTOP")
    else { preconditionFailure("Keep legacy vote and stop events") }
    visible.recordVote(option: choice, quantity: weight)
    visible.recordVote(option: nil, quantity: 1)
    visible.recordVote(option: 3, quantity: 1)
    visible.finish(legacy)
    precondition(visible.totals == [2, 2] && visible.total == 4 && visible.winner == 0)
    var guest = try parseStart(#"POLLSTART {"start":"2020-05-01T10:00:00Z","now":"2020-05-01T10:00:00Z","time":30000,"question":"Coffee?","options":["Yes","No"]}"#)
    precondition(!guest.canVote && guest.myVote == 0)
    guest.finish(ChatPoll.Result([:]))
    precondition(guest.winner == nil, "Don't name a winner for zero votes")
    var corrected = try parseStart(#"POLLSTART {"start":1600000000000,"now":1600000005000,"time":10000,"question":"Coffee?","options":["Yes","No"],"totals":[40,20],"totalvotes":59}"#)
    precondition(corrected.total == 59, "Trust server-provided total when present")
    corrected.finish(ChatPoll.Result(["totals": [25, 30]]))
    precondition(corrected.total == 55 && corrected.totals == [25, 30] && corrected.winner == 1)
    if case .other = try ChatProtocol.decode(#"POLLSTART {"start":"no date","time":30000,"question":"Lunch?","options":["Now","Later"]}"#) {
    } else { preconditionFailure("Reject malformed poll times") }

    try testCommands()
    print("Passed poll wire, timer, permission, hidden-results, acknowledgement and command regressions")
  }

  private static func parseStart(_ frame: String) throws -> ChatPoll {
    guard case .poll(let poll) = try ChatProtocol.decode(frame) else { preconditionFailure("Missing poll") }
    return poll
  }

  private static func testCommands() throws {
    let both = try ChatPollInput.parse("--Weighted --Hidden Lunch? before OR after 2M", weighted: false)
    let wire = try ChatProtocol.frame("STARTPOLL", both)
    precondition(wire == #"STARTPOLL {"hidden":true,"options":["before","after"],"question":"Lunch?","time":120000,"weighted":true}"#)
    let legacy = try ChatPollInput.parse("Coffee? 0s", weighted: true)
    precondition(legacy["weighted"] as? Bool == true && legacy["hidden"] as? Bool == false)
    precondition(legacy["options"] as? [String] == ["Yes", "No"] && legacy["time"] as? Double == 5_000)
    let flagOptions = try ChatPollInput.parse("Which flag? --hidden or --weighted 500m", weighted: false)
    precondition(flagOptions["hidden"] as? Bool == false && flagOptions["weighted"] as? Bool == false)
    precondition(flagOptions["options"] as? [String] == ["--hidden", "--weighted"] && flagOptions["time"] as? Double == 600_000)
    let standard = try ChatPollInput.parse("Naar buiten?", weighted: false)
    precondition(standard["options"] as? [String] == ["Yes", "No"] && standard["time"] as? Double == 30_000)
    for invalid in ["--weighted", "no question mark", "Where? Amsterdam", "Food? pizza or "] {
      do { _ = try ChatPollInput.parse(invalid, weighted: false); preconditionFailure("Accepted an invalid poll: \(invalid)") }
      catch ChatInputError.invalidCommand {}
    }
    precondition(ChatUser(["roles": ["ADMIN"]]).canPoll && ChatUser(["roles": ["MODERATOR"]]).canPoll)
    precondition(ChatUser(["roles": ["POLLS"]]).canPoll && !ChatUser(["roles": ["HOST"]]).canPoll)
    precondition(!ChatUser(["subscription": ["tier": 5]]).canPoll)
  }
}

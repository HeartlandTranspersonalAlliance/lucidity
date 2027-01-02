(.guild_id | type == "string" and test("^[0-9]{17,20}$"))
and (.space_id | type == "string" and startswith("!"))
and (.channels | type == "object")
and (.rooms | type == "object")
and ((.rooms | keys) == (.channels | keys))
and (.channels | keys | all(test("^[0-9]{17,20}$")))
and (.channels | all(. == "chat" or . == "read_only" or . == "private_test" or . == "announcement"))
and ([.channels[] | select(. == "announcement")] | length <= 1)
and (.rooms | all(type == "string" and startswith("!")))
and ([.rooms[]] | length == (unique | length))
and (.space_id as $s | .rooms | all(. != $s))
# Retaining an isolated test alongside community rooms is an explicit opt-in.
# Each pair still passes the live Matrix and Discord permission checks.
and (([.channels[] | select(. == "private_test")] | length) as $tests
  | $tests <= 1 and
    (if $tests == 1 and (.channels | length) > 1
     then .retain_private_test == true
     else (has("retain_private_test") | not) or .retain_private_test == false
     end))

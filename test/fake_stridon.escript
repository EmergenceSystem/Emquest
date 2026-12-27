#!/usr/bin/env escript
%% -*- erlang -*-
%% Stand-in for `stridon embed MODEL' (same wire protocol) for the tests.
%% MODEL is a text file: its Nth word says what to do with the Nth request,
%% the last word also serves all later ones. With several lines, the Nth
%% start reads the Nth line (later ones the last). The OS pid of every start
%% is appended to MODEL.pids. A text's vector is [first id, number of ids, sum].
-mode(compile).

main(["embed", Model]) ->
    ok = file:write_file(Model ++ ".pids", [os:getpid(), "\n"], [append]),
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    {ok, Bin} = file:read_file(Model),
    {ok, Pids} = file:read_file(Model ++ ".pids"),
    Lines = string:lexemes(binary_to_list(Bin), "\n"),
    Start = length(string:lexemes(Pids, "\n")),
    case string:lexemes(lists:nth(min(Start, length(Lines)), Lines), " ") of
        ["noboot"] -> halt(1);
        Words -> serve(Words)
    end.

serve([W | Ws]) ->
    Count = u32(eof),
    Reply = reply([text() || _ <- lists:seq(1, Count)]),
    act(W, Count, Reply),
    serve(case Ws of [] -> [W]; _ -> Ws end).

act("ok", N, R) -> put_reply(N, R);
act("exit", _, _) -> halt(1);
act("hang", _, _) -> timer:sleep(infinity);
act("late", N, R) -> timer:sleep(1500), put_reply(N, R);
act("chatty", N, R) -> put_reply(N, R), timer:sleep(200), out(<<"noise">>);
act("long", N, R) -> put_reply(N, <<R/binary, 0:32>>);
act("badcount", N, R) -> put_reply(N + 1, R);
act("nan", N, R) -> put_reply(N, <<16#7fc00000:32/little, (binary:part(R, 4, byte_size(R) - 4))/binary>>);
%% part of a reply, then nothing more
act("short", N, R) -> put_reply(N, binary:part(R, 0, byte_size(R) - 4)), timer:sleep(infinity);
act("shortexit", N, R) -> put_reply(N, binary:part(R, 0, byte_size(R) - 4)), halt(0).

put_reply(N, R) -> out(<<N:32/little, 3:32/little, R/binary>>).

out(B) -> ok = file:write(standard_io, B).

reply(Texts) ->
    << <<(float(hd(Ids))):32/float-little, (float(length(Ids))):32/float-little,
         (float(lists:sum(Ids))):32/float-little>> || Ids <- Texts >>.

text() -> [u32(error) || _ <- lists:seq(1, u32(error))].

u32(AtEof) ->
    case file:read(standard_io, 4) of
        {ok, <<V:32/little>>} -> V;
        eof when AtEof =:= eof -> halt(0)
    end.

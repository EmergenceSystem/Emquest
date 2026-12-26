-module(emquest_stridon_tests).
-include_lib("eunit/include/eunit.hrl").

%% shared with emquest_encoder_tests
-export([fake/1, fake_script/2, pids/1, alive/1, wait_gone/1, stop/1, cleanup/1]).

%% The fake child is a shell script around an escript: unix only.
child_test_() ->
    case os:type() of
        {unix, _} ->
            [{timeout, 60, {atom_to_list(Name), fun() -> with_fake(Script, Opts, Test) end}}
             || {Name, Script, Opts, Test} <- cases()];
        _ -> []
    end.

cases() ->
    [{right_vectors, "ok", #{}, fun right_vectors/1},
     {bad_requests, "ok", #{}, fun bad_requests/1},
     {exits, "exit", #{}, fun fails_at_once/1},
     {does_not_boot, "noboot", #{}, fun fails_at_once/1},
     {short_then_exit, "shortexit", #{}, fun fails_at_once/1},
     {too_long, "long", #{}, fun fails_at_once/1},
     {bad_count, "badcount", #{}, fun fails_at_once/1},
     {not_a_number, "nan", #{}, fun(F) -> ?assertEqual(error, run(F, [[1]])) end},
     {hangs, "ok hang", #{}, fun misses_deadline/1},
     {short_then_hangs, "ok short", #{}, fun misses_deadline/1},
     {late_reply, "ok late", #{}, fun misses_deadline/1},
     {no_deadline, "ok hang", #{reply_max_ms => 500}, fun no_deadline/1},
     {killed_while_idle, "ok", #{}, fun killed_while_idle/1},
     {unasked_output, "chatty", #{}, fun unasked_output/1},
     {pause, "exit", #{pause_ms => 1000}, fun pause/1},
     {success_resets_count, "ok exit", #{}, fun success_resets_count/1},
     {other_command, "ok", #{}, fun other_command/1},
     {second_caller, "ok hang", #{}, fun second_caller/1},
     {stop_idle, "ok", #{}, fun stop_idle/1},
     {stop_busy, "ok hang", #{}, fun stop_busy/1}].

right_vectors(F) ->
    ?assertEqual({ok, [[7.0, 3.0, 24.0], [5.0, 1.0, 5.0]]}, run(F, [[7, 8, 9], [5]])),
    ?assertEqual({ok, [[5.0, 1.0, 5.0], [7.0, 3.0, 24.0]]}, run(F, [[5], [7, 8, 9]])),
    Many = [lists:seq(I, I + 127) || I <- lists:seq(1, 256)],
    {ok, Vs} = run(F, Many),
    ?assertEqual([[float(hd(T)), 128.0, float(lists:sum(T))] || T <- Many], Vs),
    ?assertEqual(1, length(pids(F))).

%% never sent: the child would exit on them
bad_requests(F) ->
    {ok, _} = run(F, [[1]]),
    ?assertEqual({ok, []}, run(F, [])),
    ?assertEqual(error, run(F, [[1], []])),
    ?assertEqual(error, run(F, lists:duplicate(257, [1]))),
    ?assertEqual(error, emquest_stridon:embed(F, [ids([1])], now_ms())),
    {ok, _} = run(F, [[1]]),
    ?assertEqual(1, length(pids(F))).

fails_at_once(F) ->
    {Us, R} = timer:tc(fun() -> run(F, [[1, 2]]) end),
    ?assertEqual(error, R),
    ?assert(Us < 9000000),
    [P] = pids(F),
    wait_gone(P),
    script(F, "ok"),
    ?assertEqual({ok, [[1.0, 2.0, 3.0]]}, run(F, [[1, 2]])),
    ?assertEqual(2, length(pids(F))).

misses_deadline(F) ->
    {ok, _} = run(F, [[1]]),
    {Us, R} = timer:tc(fun() -> run(F, [[1, 2]], 500) end),
    ?assertEqual(error, R),
    ?assert(Us >= 500000 andalso Us < 1500000),
    [P] = pids(F),
    wait_gone(P),
    script(F, "ok"),
    %% its own answer, not the late one
    ?assertEqual({ok, [[3.0, 1.0, 3.0]]}, run(F, [[3]])),
    ?assertEqual(2, length(pids(F))).

no_deadline(F) ->
    %% the starting child may itself miss this short limit
    _ = emquest_stridon:embed(F, [ids([1])], infinity),
    ?assertEqual(error, emquest_stridon:embed(F, [ids([1])], infinity)).

killed_while_idle(F) ->
    {ok, _} = run(F, [[1]]),
    [P] = pids(F),
    os:cmd("kill -KILL " ++ P),
    wait_gone(P),
    ?assertEqual({ok, [[1.0, 1.0, 1.0]]}, run(F, [[1]])),
    ?assertEqual(2, length(pids(F))).

unasked_output(F) ->
    {ok, _} = run(F, [[1]]),
    [P] = pids(F),
    wait_gone(P),
    ?assertEqual({ok, [[2.0, 1.0, 2.0]]}, run(F, [[2]])).

pause(F) ->
    [?assertEqual(error, run(F, [[1]])) || _ <- [1, 2, 3]],
    ?assertEqual(3, length(pids(F))),
    script(F, "ok"),
    ?assertEqual(error, run(F, [[1]])),
    ?assertEqual(3, length(pids(F))),
    timer:sleep(1100),
    ?assertMatch({ok, _}, run(F, [[1]])),
    ?assertEqual(4, length(pids(F))).

success_resets_count(F) ->
    [begin
         ?assertMatch({ok, _}, run(F, [[1]])),
         ?assertEqual(error, run(F, [[1]]))
     end || _ <- lists:seq(1, 4)],
    ?assertEqual(4, length(pids(F))).

other_command(F = {Bin, Model}) ->
    {ok, _} = run(F, [[1]]),
    [P] = pids(F),
    Other = {Bin, Model ++ "2"},
    script(Other, "ok"),
    ?assertMatch({ok, _}, run(Other, [[1]])),
    wait_gone(P),
    ?assertEqual(1, length(pids(Other))).

%% The one caller (the encoder) died and its successor asks: the old
%% answer must not reach it.
second_caller(F) ->
    {ok, _} = run(F, [[1]]),
    Pid = spawn(fun() -> run(F, [[1]]) end),
    timer:sleep(300),
    exit(Pid, kill),
    script(F, "ok"),
    ?assertEqual({ok, [[4.0, 1.0, 4.0]]}, run(F, [[4]])),
    [P1, _] = pids(F),
    wait_gone(P1).

stop_idle(F) ->
    {ok, _} = run(F, [[1]]),
    [P] = pids(F),
    stop(emquest_stridon),
    ?assertEqual(false, alive(P)).

stop_busy(F) ->
    {ok, _} = run(F, [[1]]),
    [P] = pids(F),
    Me = self(),
    spawn(fun() -> Me ! {busy, run(F, [[1]])} end),
    timer:sleep(300),
    stop(emquest_stridon),
    ?assertEqual(false, alive(P)),
    receive {busy, R} -> ?assertEqual(error, R) after 1000 -> ?assert(false) end.

not_started_test() ->
    stop(emquest_stridon),
    ?assertEqual(error, emquest_stridon:embed({"bin", "model"}, [ids([1])], now_ms() + 1000)).

cannot_start_test() ->
    stop(emquest_stridon),
    {ok, _} = emquest_stridon:start_link(),
    ?assertEqual(error, emquest_stridon:embed({"/nowhere/bin", "model"}, [ids([1])], now_ms() + 1000)),
    stop(emquest_stridon).

%%--------------------------------------------------------------------

with_fake(Script, Opts, Test) ->
    F = fake(Script),
    stop(emquest_stridon),
    {ok, _} = emquest_stridon:start_link(Opts),
    try Test(F)
    after
        stop(emquest_stridon),
        cleanup(F)
    end.

run(F, Texts) -> run(F, Texts, 10000).
run(F, Texts, Ms) -> emquest_stridon:embed(F, [ids(T) || T <- Texts], now_ms() + Ms).

ids(L) -> << <<I:32/signed-little>> || I <- L >>.

now_ms() -> erlang:monotonic_time(millisecond).

%% A fresh directory with an executable and its script: {Bin, Model}.
fake(Script) ->
    Dir = filename:join(tmp(), "emq_stridon_" ++ os:getpid() ++ "_"
                        ++ integer_to_list(erlang:unique_integer([positive]))),
    Bin = filename:join(Dir, "stridon"),
    Model = filename:join(Dir, "model"),
    ok = filelib:ensure_dir(Bin),
    Src = filename:join(filename:dirname(proplists:get_value(source, ?MODULE:module_info(compile))),
                        "fake_stridon.escript"),
    %% `exec' keeps the pid
    ok = file:write_file(Bin, ["#!/bin/sh\nexec ", os:find_executable("escript"), " '", Src, "' \"$@\"\n"]),
    ok = file:change_mode(Bin, 8#755),
    ok = file:write_file(Model, Script),
    {Bin, Model}.

script(F, Script) -> fake_script(F, Script).
fake_script({_, Model}, Script) -> ok = file:write_file(Model, Script).

%% The OS pid of every start so far.
pids({_, Model}) ->
    case file:read_file(Model ++ ".pids") of
        {ok, B} -> string:lexemes(binary_to_list(B), "\n");
        _ -> []
    end.

alive(P) -> os:cmd("kill -0 " ++ P ++ " 2>/dev/null && echo up") =/= "".

wait_gone(P) -> wait_gone(P, 40).
wait_gone(P, 0) -> ?assertEqual({P, gone}, {P, alive});
wait_gone(P, N) ->
    case alive(P) of
        false -> ok;
        true -> timer:sleep(50), wait_gone(P, N - 1)
    end.

cleanup({Bin, _}) -> file:del_dir_r(filename:dirname(Bin)).

tmp() ->
    case os:getenv("TMPDIR") of
        false -> case os:getenv("TEMP") of false -> "/tmp"; T -> T end;
        T -> T
    end.

stop(Name) ->
    case whereis(Name) of
        undefined -> ok;
        P -> unlink(P), gen_server:stop(P, shutdown, 5000)
    end.

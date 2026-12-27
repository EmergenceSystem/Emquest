-module(emquest_encoder_tests).
-include_lib("eunit/include/eunit.hrl").

disabled_by_default_test() ->
    ?assertEqual(false, emquest_encoder:enabled()),
    ?assertEqual(error, emquest_encoder:embed_many([<<"x">>])),
    ?assertEqual(false, code:is_loaded(onyx)).

em_hf_falls_back_to_http_when_disabled_test() ->
    %% unused port: independent of any hf_topics running on the host
    application:set_env(emquest, hf_url, "http://127.0.0.1:1/embed"),
    R = em_hf:embed(<<"x">>),
    application:unset_env(emquest, hf_url),
    ?assertEqual(error, R).

em_hf_falls_back_to_http_when_encoder_errors_test() ->
    Port = 19631,
    Me = self(),
    application:ensure_all_started(cowboy),
    application:ensure_all_started(inets),
    {ok, _} = cowboy:start_clear(hf_stub, [{port, Port}],
        #{env => #{dispatch => cowboy_router:compile(
            [{'_', [{"/embed", hf_stub_handler, Me}]}])}}),
    application:set_env(emquest, hf_url, "http://127.0.0.1:19631/embed"),
    %% encoder on, no loaded model: the encoder answers `error'
    Conf = conf_override("[evidence]
encoder = on
model_dir = nowhere
"),
    try
        ?assertEqual(true, emquest_encoder:enabled()),
        ?assertEqual({ok, [0.5, 0.25]}, em_hf:embed(<<"x">>)),
        receive hf_stub_hit -> ok after 1000 -> ?assert(false) end
    after
        conf_restore(Conf),
        application:unset_env(emquest, hf_url),
        cowboy:stop_listener(hf_stub),
        stop()
    end.

real_model_test_() ->
    case os:getenv("EMQUEST_MODEL_DIR") of
        false -> [];
        Dir ->
            case filelib:is_regular(filename:join(Dir, "model.onnx")) of
                false -> [];
                true -> {timeout, 120, fun() -> real_model(Dir) end}
            end
    end.

real_model(Dir) ->
    {ok, _} = restart(#{preload => Dir}),
    wait_ready(Dir, 100),
    Texts = [<<"tour Eiffel">>, <<"la tour Eiffel à Paris"/utf8>>, <<"recette de crêpes"/utf8>>],
    {Us, {ok, [Q, A, B]}} = timer:tc(fun() -> emquest_encoder:embed_many_dir(Dir, Texts, 30000) end),
    io:format(user, "encode ~p sentences (model loaded): ~p ms (~p ms each)~n",
              [length(Texts), Us div 1000, Us div 1000 div length(Texts)]),
    ?assertEqual(384, length(Q)),
    ?assert(cos(Q, A) > cos(Q, B)),
    stop().

wait_ready(_Dir, 0) -> ?assert(false);
wait_ready(Dir, N) ->
    case emquest_encoder:embed_many_dir(Dir, [<<"x">>], 30000) of
        {ok, _} -> ok;
        error -> timer:sleep(200), wait_ready(Dir, N - 1)
    end.

loading_returns_error_immediately_test() ->
    {ok, _} = restart(#{preload => "d", loader => fun(_) -> timer:sleep(2000), {error, slow} end}),
    {Us, R} = timer:tc(fun() -> emquest_encoder:embed_many_dir("d", [<<"x">>], 4000) end),
    stop(),
    ?assertEqual(error, R),
    ?assert(Us < 100000).

failed_load_backoff_test() ->
    Me = self(),
    Loader = fun(D) -> Me ! {load_attempt, D}, {error, nope} end,
    {ok, _} = restart(#{loader => Loader}),
    ?assertEqual(error, emquest_encoder:embed_many_dir("bad", [<<"x">>], 4000)),
    receive {load_attempt, "bad"} -> ok after 1000 -> ?assert(false) end,
    timer:sleep(200),
    ?assertEqual(error, emquest_encoder:embed_many_dir("bad", [<<"x">>], 4000)),
    timer:sleep(200),
    ?assertEqual(error, emquest_encoder:embed_many_dir("bad", [<<"x">>], 4000)),
    Extra = receive {load_attempt, _} -> true after 300 -> false end,
    stop(),
    ?assertEqual(false, Extra).

bad_model_returns_error_not_exception_test() ->
    {ok, _} = restart(#{loader => fun(_) -> #{} end}),
    _ = emquest_encoder:embed_many_dir("m", [<<"x">>], 1000),
    timer:sleep(200),
    R = emquest_encoder:embed_many_dir("m", [<<"x">>], 1000),
    stop(),
    ?assertEqual(error, R).

loader_killed_marks_slot_failed_test() ->
    Me = self(),
    Loader = fun(_) -> Me ! {loader, self()}, timer:sleep(infinity) end,
    {ok, Srv} = restart(#{preload => "d", loader => Loader}),
    LPid = receive {loader, P} -> P after 1000 -> ?assert(false) end,
    exit(LPid, kill),
    %% the DOWN is handled before this call: embed answers error, and the
    %% slot is `failed', not stuck in `loading'
    ?assertEqual(error, emquest_encoder:embed_many_dir("d", [<<"x">>], 1000)),
    {st, Slots, Loaders, _} = sys:get_state(Srv),
    stop(),
    ?assertMatch(#{"d" := {failed, _}}, Slots),
    ?assertEqual(0, map_size(Loaders)).

expired_deadline_stops_encoding_test() ->
    Model = #{},
    {ok, _} = restart(#{preload => "m", loader => fun(_) -> Model end}),
    timer:sleep(100),
    %% a ready (if useless) model: a zero timeout expires before any text is encoded
    R = emquest_encoder:embed_many_dir("m", [<<"x">>, <<"y">>], 0),
    stop(),
    ?assertEqual(error, R).

%% --- stridon ---

%% configured, but the files are missing: straight to ONNX
stridon_missing_uses_onnx_test() ->
    Me = self(),
    Conf = stridon_conf({"/nowhere/stridon", "/nowhere/model"}, "d"),
    try
        ?assertEqual(undefined, emquest_stridon:configured()),
        {ok, _} = restart(#{loader => fun(K) -> Me ! {load, K}, {error, nope} end}),
        receive {load, K} -> ?assertEqual("d", K) after 1000 -> ?assert(false) end,
        ?assertEqual(error, emquest_encoder:embed_many([<<"a">>]))
    after
        stop(),
        conf_restore(Conf)
    end.

supervised_test() ->
    Old = os:getenv("EMQUEST_HTTP"),
    os:putenv("EMQUEST_HTTP", "false"),
    {ok, {_, Children}} = emquest_sup:init([]),
    case Old of false -> os:unsetenv("EMQUEST_HTTP"); _ -> os:putenv("EMQUEST_HTTP", Old) end,
    ?assertMatch([#{start := {emquest_stridon, start_link, []}, restart := permanent}],
                 [C || C = #{id := emquest_stridon} <- Children]).

stridon_test_() ->
    case os:type() of
        {unix, _} ->
            [{timeout, 60, {Name, fun() -> with_stridon(Script, Test) end}}
             || {Name, Script, Test} <-
                    [{"vectors", "ok", fun stridon_vectors/1},
                     {"exit, then back", "exit", fun stridon_exit/1},
                     {"one failure", "exit\nok", fun stridon_one_failure/1},
                     {"too little time", "ok", fun stridon_too_little_time/1},
                     {"deadline", "ok hang", fun stridon_deadline/1},
                     {"bad text", "ok", fun stridon_bad_text/1}]];
        _ -> []
    end.

%% 40 texts of 1 to 40 words "a" (id 3), in order, over several requests
%% and without loading ONNX: a fake vector is [first id, ids, sum of ids],
%% [CLS] is 1 and [SEP] 2
stridon_vectors(_) ->
    Texts = [iolist_to_binary(lists:duplicate(N, <<"a ">>)) || N <- lists:seq(1, 40)],
    ?assertEqual({ok, [[1.0, N + 2.0, 3.0 * N + 3.0] || N <- lists:seq(1, 40)]},
                 emquest_encoder:embed_many(Texts, 20000)),
    %% cut at 128 tokens
    ?assertEqual({ok, [[1.0, 128.0, 381.0]]},
                 emquest_encoder:embed_many([binary:copy(<<"a ">>, 500)], 20000)),
    ?assertEqual({ok, []}, emquest_encoder:embed_many([])),
    ?assertEqual([], onnx_loads()).

stridon_exit(F) ->
    ?assertEqual(error, emquest_encoder:embed_many([<<"a">>], 20000)),
    timer:sleep(200),
    ?assertEqual([dir()], onnx_loads()),
    emquest_stridon_tests:fake_script(F, "ok"),
    ?assertEqual({ok, [[1.0, 3.0, 6.0]]}, emquest_encoder:embed_many([<<"a">>], 20000)).

%% a single failure is retried with a new child, not with ONNX
stridon_one_failure(F) ->
    ?assertEqual({ok, [[1.0, 3.0, 6.0]]}, emquest_encoder:embed_many([<<"a">>], 20000)),
    ?assertEqual(2, length(emquest_stridon_tests:pids(F))),
    ?assertEqual([], onnx_loads()).

%% 16 texts of 128 tokens in 1.5 s: no child is lost and ONNX is not loaded
stridon_too_little_time(F) ->
    {ok, _} = emquest_encoder:embed_many([<<"a">>], 20000),
    Long = lists:duplicate(16, binary:copy(<<"a ">>, 200)),
    ?assertEqual(error, emquest_encoder:embed_many(Long, 1500)),
    ?assertMatch({ok, _}, emquest_encoder:embed_many(Long, 20000)),
    ?assertEqual(1, length(emquest_stridon_tests:pids(F))),
    ?assertEqual([], onnx_loads()).

%% no time left: ONNX would not help, so it is not loaded
stridon_deadline(_) ->
    {ok, _} = emquest_encoder:embed_many([<<"a">>], 20000),
    {Us, R} = timer:tc(fun() -> emquest_encoder:embed_many([<<"a">>], 500) end),
    ?assertEqual(error, R),
    ?assert(Us < 1000000),
    timer:sleep(1200),
    ?assertEqual([], onnx_loads()),
    ?assertMatch({ok, _}, emquest_encoder:embed_many([<<"a">>], 20000)).

stridon_bad_text(_) ->
    ?assertEqual(error, emquest_encoder:embed_many([<<"a">>, not_a_text], 20000)),
    ?assertEqual([], onnx_loads()),
    ?assertMatch({ok, _}, emquest_encoder:embed_many([<<"a">>], 20000)).

%% the real ONNX model takes over from a child that always exits
stridon_onnx_fallback_test_() ->
    case {os:type(), os:getenv("EMQUEST_MODEL_DIR")} of
        {{unix, _}, Dir} when is_list(Dir) ->
            {timeout, 120, fun() -> stridon_onnx_fallback(Dir) end};
        _ -> []
    end.

stridon_onnx_fallback(Dir) ->
    F = emquest_stridon_tests:fake("exit"),
    Conf = stridon_conf(F, Dir),
    try
        {ok, _} = emquest_stridon:start_link(),
        {ok, _} = restart(#{}),
        [V] = wait_vectors([<<"tour Eiffel">>], 200),
        ?assertEqual(384, length(V))
    after
        stop(),
        emquest_stridon_tests:stop(emquest_stridon),
        conf_restore(Conf),
        emquest_stridon_tests:cleanup(F)
    end.

wait_vectors(Texts, N) when N > 0 ->
    case emquest_encoder:embed_many(Texts, 30000) of
        {ok, Vs} -> Vs;
        error -> timer:sleep(200), wait_vectors(Texts, N - 1)
    end.

with_stridon(Script, Test) ->
    F = emquest_stridon_tests:fake(Script),
    ok = filelib:ensure_dir(filename:join(dir(), "x")),
    ok = file:write_file(filename:join(dir(), "tokenizer.json"),
                         json:encode(#{model => #{type => <<"WordPiece">>, unk_token => <<"[UNK]">>,
                                                  vocab => #{<<"[UNK]">> => 0, <<"[CLS]">> => 1,
                                                             <<"[SEP]">> => 2, <<"a">> => 3}}})),
    Conf = stridon_conf(F, dir()),
    Me = self(),
    Loader = fun({tok, D}) -> {ok, T} = tok:load(filename:join(D, "tokenizer.json")), #{tok => T};
                (D) -> Me ! {onnx_load, D}, {error, nope}
             end,
    try
        {ok, _} = emquest_stridon:start_link(),
        {ok, _} = restart(#{loader => Loader}),
        timer:sleep(300),
        Test(F)
    after
        stop(),
        emquest_stridon_tests:stop(emquest_stridon),
        conf_restore(Conf),
        emquest_stridon_tests:cleanup(F),
        file:del_dir_r(dir())
    end.

onnx_loads() ->
    receive {onnx_load, D} -> [D | onnx_loads()] after 0 -> [] end.

dir() -> filename:join(os_tmp(), "emq_tok_" ++ os:getpid()).

stridon_conf({Bin, Model}, Dir) ->
    conf_override(["[evidence]\nencoder = on\nmodel_dir = ", Dir,
                   "\nstridon_bin = ", Bin, "\nstridon_model = ", Model, "\n"]).

%% Point HOME at a temp dir holding an emergence.conf (both the unix and
%% the windows lookup locations); restored by conf_restore/1.
conf_override(Conf) ->
    Old = os:getenv("HOME"),
    Tmp = filename:join(os_tmp(), "emq_enc_" ++ integer_to_list(erlang:unique_integer([positive]))),
    [begin
         ok = filelib:ensure_dir(filename:join([Tmp | Sub] ++ ["x"])),
         ok = file:write_file(filename:join([Tmp | Sub] ++ ["emergence.conf"]), Conf)
     end || Sub <- [[".config", "emergence"], ["AppData", "Roaming", "emergence"]]],
    os:putenv("HOME", Tmp),
    emconf:flush(),
    {Old, Tmp}.

conf_restore({Old, Tmp}) ->
    case Old of
        false -> os:unsetenv("HOME");
        _ -> os:putenv("HOME", Old)
    end,
    emconf:flush(),
    file:del_dir_r(Tmp).

os_tmp() ->
    case os:getenv("TMPDIR") of
        false -> case os:getenv("TEMP") of false -> "/tmp"; T -> T end;
        T -> T
    end.

cos(A, B) -> lists:sum([X * Y || {X, Y} <- lists:zip(A, B)]).

restart(Opts) ->
    stop(),
    emquest_encoder:start_link(Opts).

stop() ->
    case whereis(emquest_encoder) of
        undefined -> ok;
        P ->
            unlink(P),
            Ref = monitor(process, P),
            exit(P, shutdown),
            receive {'DOWN', Ref, _, _, _} -> ok end
    end.

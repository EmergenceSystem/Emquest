-module(emquest_encoder_tests).
-include_lib("eunit/include/eunit.hrl").

disabled_by_default_test() ->
    ?assertEqual(false, emquest_encoder:enabled()),
    ?assertEqual(error, emquest_encoder:embed_many([<<"x">>])),
    ?assertEqual(false, code:is_loaded(onyx)).

em_hf_falls_back_to_http_when_disabled_test() ->
    ?assertEqual(error, em_hf:embed(<<"x">>)).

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

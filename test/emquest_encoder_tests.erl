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
    {ok, _} = start_encoder(),
    Texts = [<<"tour Eiffel">>, <<"la tour Eiffel à Paris"/utf8>>, <<"recette de crêpes"/utf8>>],
    {Us, {ok, [Q, A, B]}} = timer:tc(fun() -> emquest_encoder:embed_many_dir(Dir, Texts) end),
    io:format(user, "encode ~p sentences: ~p ms (~p ms each)~n",
              [length(Texts), Us div 1000, Us div 1000 div length(Texts)]),
    ?assertEqual(384, length(Q)),
    ?assert(cos(Q, A) > cos(Q, B)).

cos(A, B) -> lists:sum([X * Y || {X, Y} <- lists:zip(A, B)]).

start_encoder() ->
    case emquest_encoder:start_link() of
        {error, {already_started, P}} -> {ok, P};
        R -> R
    end.

%%%-------------------------------------------------------------------
%%% @doc emquest_encoder - in-process multilingual MiniLM sentence encoder.
%%%
%%% Replaces the external hf_topics `/embed' service (and kobold) once
%%% switched on with `[evidence] encoder = on' and `model_dir = <dir>'
%%% (a directory holding `tokenizer.json' and `model.onnx'). OFF by
%%% default: nothing from tok/onyx is touched until the first call made
%%% while enabled, so a disabled node pays no memory for the model.
%%%
%%% Encoding: tok with max_length 128, inputs trimmed to their real
%%% token length before `onyx:run', mean pooling over the tokens, L2
%%% normalisation. Vectors come back as float lists.
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_encoder).
-behaviour(gen_server).

-export([start_link/0, enabled/0, embed_many/1, embed_many_dir/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(MAX_TOKENS, 128).
-define(CALL_TIMEOUT, 30000).

-record(st, {models = #{} :: #{string() => map() | {error, term()}}}).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc True when `[evidence] encoder' is on and `model_dir' is set.
-spec enabled() -> boolean().
enabled() ->
    emconf:get_bool("evidence", "encoder", false)
        andalso emconf:get_string("evidence", "model_dir", "") =/= "".

%% @doc Embed texts with the configured model; `error' when disabled,
%% the model is missing, or anything crashes.
-spec embed_many([binary()]) -> {ok, [[float()]]} | error.
embed_many(Texts) ->
    case enabled() of
        false -> error;
        true -> embed_many_dir(emconf:get_string("evidence", "model_dir", ""), Texts)
    end.

%% @doc Embed texts with the model in Dir, regardless of configuration.
-spec embed_many_dir(file:filename(), [binary()]) -> {ok, [[float()]]} | error.
embed_many_dir(_Dir, []) ->
    {ok, []};
embed_many_dir(Dir, Texts) when is_list(Texts) ->
    try gen_server:call(?MODULE, {embed, Dir, Texts}, ?CALL_TIMEOUT)
    catch _:_ -> error
    end.

%%====================================================================
%% gen_server
%%====================================================================

init([]) -> {ok, #st{}}.

handle_call({embed, Dir, Texts}, _From, S0) ->
    {Model, S1} = model(Dir, S0),
    Reply = case Model of
                {error, _} -> error;
                _ -> try {ok, [encode(Model, T) || T <- Texts]}
                     catch _:_ -> error
                     end
            end,
    {reply, Reply, S1};
handle_call(_, _, S) -> {reply, error, S}.

handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.

%%====================================================================
%% Internal
%%====================================================================

model(Dir, S = #st{models = Ms}) ->
    case Ms of
        #{Dir := {error, _}} ->
            %% Retry a failed load on the next call (the dir may appear later).
            M = load(Dir),
            {M, S#st{models = Ms#{Dir => M}}};
        #{Dir := M} -> {M, S};
        _ ->
            M = load(Dir),
            {M, S#st{models = Ms#{Dir => M}}}
    end.

load(Dir) ->
    try
        {ok, Tok} = tok:load(filename:join(Dir, "tokenizer.json")),
        {ok, Sess} = onyx:load(filename:join(Dir, "model.onnx")),
        Inputs = maps:get(inputs, Sess),
        {_, _, DType} = lists:keyfind(<<"input_ids">>, 1, Inputs),
        [{Out, OutShape, f32} | _] = maps:get(outputs, Sess),
        #{tok => Tok, sess => Sess, dtype => DType,
          names => [N || {N, _, _} <- Inputs],
          out => Out, dim => lists:last(OutShape)}
    catch
        C:R -> {error, {C, R}}
    end.

encode(#{tok := Tok, sess := Sess, dtype := DT, names := Names, out := Out, dim := Dim},
       Text) ->
    {IdsBin, MaskBin, _} = tok:encode(Tok#{max_length => ?MAX_TOKENS}, Text),
    N = length([1 || <<1:32/signed-little>> <= MaskBin]),
    Ids = binary:part(IdsBin, 0, N * 4),
    All = #{<<"input_ids">> => {int(Ids, DT), [1, N], DT},
            <<"attention_mask">> => {int(ones(N), DT), [1, N], DT},
            <<"token_type_ids">> => {int(zeros(N), DT), [1, N], DT}},
    {ok, Outs} = onyx:run(Sess, maps:with(Names, All)),
    {Hidden, _Shape, f32} = maps:get(Out, Outs),
    normalize(mean_rows(Hidden, N, Dim)).

ones(N) -> binary:copy(<<1:32/signed-little>>, N).
zeros(N) -> binary:copy(<<0:32/signed-little>>, N).

int(I32, i32) -> I32;
int(I32, i64) -> << <<V:64/signed-little>> || <<V:32/signed-little>> <= I32 >>.

%% Mean of the N rows (Dim floats each) of an f32 LE matrix.
mean_rows(Bin, N, Dim) ->
    RowBytes = Dim * 4,
    Zero = lists:duplicate(Dim, 0.0),
    Sum = lists:foldl(
            fun(R, Acc) -> add(binary:part(Bin, R * RowBytes, RowBytes), Acc) end,
            Zero, lists:seq(0, N - 1)),
    [X / N || X <- Sum].

add(<<X:32/float-little, Rest/binary>>, [A | As]) -> [A + X | add(Rest, As)];
add(<<>>, []) -> [].

normalize(V) ->
    Norm = math:sqrt(lists:sum([X * X || X <- V])),
    D = case Norm < 1.0e-12 of true -> 1.0; false -> Norm end,
    [X / D || X <- V].

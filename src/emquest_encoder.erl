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
%%%
%%% Concurrency: encoding runs inside the gen_server, so calls are
%%% serialised. A call carries its own deadline (the caller's timeout):
%%% the server stops encoding and answers `error' once it has passed, and
%%% skips requests that were already stale when dequeued, so callers that
%%% timed out do not keep the server busy (at most one text overshoots).
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_encoder).
-behaviour(gen_server).

-export([start_link/0, start_link/1, enabled/0, embed_many/1, embed_many/2,
         embed_many_dir/3]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2]).

-define(MAX_TOKENS, 128).
-define(DEFAULT_TIMEOUT, 4000).
-define(RETRY_AFTER_MS, 60000).

%% Per model dir: ready (model map), loading (async loader running), or
%% failed (monotonic ms of the failure; retried after ?RETRY_AFTER_MS).
-type slot() :: {ready, map()} | loading | {failed, integer()}.
-record(st, {slots = #{} :: #{term() => slot()},
             %% running loaders: pid => {monitor ref, dir}
             loaders = #{} :: #{pid() => {reference(), term()}},
             loader :: fun((term()) -> map() | {error, term()})}).

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() -> start_link(#{}).

%% @doc Options (test hooks): `loader' (fun(Dir) -> Model | {error, _}),
%% `preload' (a dir to load at start, regardless of configuration).
-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

%% @doc True when `[evidence] encoder' is on and `model_dir' is set.
-spec enabled() -> boolean().
enabled() ->
    emconf:get_bool("evidence", "encoder", false)
        andalso emconf:get_string("evidence", "model_dir", "") =/= "".

%% @doc Embed texts with the configured model (4 s call timeout).
-spec embed_many([binary()]) -> {ok, [[float()]]} | error.
embed_many(Texts) -> embed_many(Texts, ?DEFAULT_TIMEOUT).

%% @doc Embed texts; `error' when disabled, the model is still loading or
%% missing, the call times out, or anything crashes.
-spec embed_many([binary()], timeout()) -> {ok, [[float()]]} | error.
embed_many(Texts, Timeout) ->
    case enabled() of
        false -> error;
        true -> embed_many_dir(emconf:get_string("evidence", "model_dir", ""), Texts, Timeout)
    end.

%% @doc Embed texts with the model in Dir, regardless of configuration.
-spec embed_many_dir(file:filename(), [binary()], timeout()) -> {ok, [[float()]]} | error.
embed_many_dir(_Dir, [], _Timeout) ->
    {ok, []};
embed_many_dir(Dir, Texts, Timeout) when is_list(Texts) ->
    Deadline = case Timeout of
                   infinity -> infinity;
                   _ -> now_ms() + Timeout
               end,
    try gen_server:call(?MODULE, {embed, Dir, Texts, Deadline}, Timeout)
    catch _:_ -> error
    end.

%%====================================================================
%% gen_server
%%====================================================================

init(Opts) ->
    S = #st{loader = maps:get(loader, Opts, fun load/1)},
    Preload = case maps:find(preload, Opts) of
                  {ok, D} -> D;
                  error ->
                      case enabled() of
                          true -> emconf:get_string("evidence", "model_dir", "");
                          false -> undefined
                      end
              end,
    {ok, S, {continue, {preload, Preload}}}.

handle_continue({preload, undefined}, S) -> {noreply, S};
handle_continue({preload, Dir}, S) -> {noreply, start_load(Dir, S)}.

handle_call({embed, Dir, Texts, Deadline}, _From, S = #st{slots = Sl}) ->
    case maps:get(Dir, Sl, undefined) of
        {ready, Model} ->
            Reply = try encode_all(Model, Texts, Deadline)
                    catch _:_ -> error
                    end,
            {reply, Reply, S};
        loading ->
            {reply, error, S};
        {failed, At} ->
            case now_ms() - At >= ?RETRY_AFTER_MS of
                true -> {reply, error, start_load(Dir, S)};
                false -> {reply, error, S}
            end;
        undefined ->
            {reply, error, start_load(Dir, S)}
    end;
handle_call(_, _, S) -> {reply, error, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({loaded, Dir, Pid, Result}, S = #st{slots = Sl, loaders = Ls}) ->
    case maps:take(Pid, Ls) of
        {{Ref, _}, Ls1} -> erlang:demonitor(Ref, [flush]);
        error -> Ls1 = Ls
    end,
    Slot = case Result of
               {error, _} -> {failed, now_ms()};
               Model -> {ready, Model}
           end,
    {noreply, S#st{slots = Sl#{Dir => Slot}, loaders = Ls1}};
%% the loader died without answering (killed): the slot would stay
%% `loading' forever, so mark it failed (retried after the backoff)
handle_info({'DOWN', _Ref, process, Pid, _Why}, S = #st{slots = Sl, loaders = Ls}) ->
    case maps:take(Pid, Ls) of
        {{_, Dir}, Ls1} ->
            Sl1 = case maps:get(Dir, Sl, undefined) of
                      loading -> Sl#{Dir => {failed, now_ms()}};
                      _ -> Sl
                  end,
            {noreply, S#st{slots = Sl1, loaders = Ls1}};
        error -> {noreply, S}
    end;
handle_info(_, S) -> {noreply, S}.

%%====================================================================
%% Internal
%%====================================================================

now_ms() -> erlang:monotonic_time(millisecond).

start_load(Dir, S = #st{slots = Sl, loaders = Ls, loader = Loader}) ->
    Self = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
                  R = try Loader(Dir) catch C:E -> {error, {C, E}} end,
                  Self ! {loaded, Dir, self(), R}
              end),
    S#st{slots = Sl#{Dir => loading}, loaders = Ls#{Pid => {Ref, Dir}}}.

%% Encode in order; `error' once the caller's deadline has passed.
encode_all(Model, Texts, Deadline) ->
    encode_all(Model, Texts, Deadline, []).

encode_all(_Model, [], _Deadline, Acc) -> {ok, lists:reverse(Acc)};
encode_all(Model, [T | Rest], Deadline, Acc) ->
    case Deadline =/= infinity andalso now_ms() >= Deadline of
        true -> error;
        false -> encode_all(Model, Rest, Deadline, [encode(Model, T) | Acc])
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

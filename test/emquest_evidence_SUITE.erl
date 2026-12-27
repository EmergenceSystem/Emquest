-module(emquest_evidence_SUITE).
-include_lib("common_test/include/ct.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([evidence_after_reorder/1, evidence_on_slow_wiki/1,
         evidence_on_cached_replay/1, evidence_from_raw_items/1,
         cached_evidence_skips_wiki/1, empty_wiki_not_cached/1,
         wiki_two_articles/1, wiki_retries_when_busy/1]).
%% encode fun for wiki_two_articles/1
-export([encode/2]).

-define(QPORT, 19621).
-define(WPORT, 19622).

all() -> [evidence_after_reorder, evidence_on_slow_wiki, evidence_on_cached_replay, evidence_from_raw_items,
       cached_evidence_skips_wiki, empty_wiki_not_cached,
       wiki_two_articles, wiki_retries_when_busy].

init_per_suite(Config) ->
    %% spec-sheet cards must not reach the real Wikipedia from tests (an empty base is never allowed: they fail at once)
    application:set_env(emquest, facts_wiki_api_url, ""),
    application:set_env(emquest, facts_wikidata_api_url, ""),
    application:ensure_all_started(cowboy),
    application:ensure_all_started(kvex),
    application:ensure_all_started(inets),
    catch application:ensure_all_started(em_cache),
    Config.

end_per_suite(_Config) -> ok.

init_per_testcase(_Case, Config) ->
    emquest_ratelimit:init(),
    {ok, _} = cowboy:start_clear(ev_query_listener, [{port, ?QPORT}],
        #{env => #{dispatch => cowboy_router:compile(
            [{'_', [{"/query", emquest_handler, query}]}])}}),
    {ok, _} = cowboy:start_clear(ev_wiki_listener, [{port, ?WPORT}],
        #{env => #{dispatch => cowboy_router:compile(
            [{'_', [{"/w/api.php", mock_wiki_handler, #{}}]}])}}),
    application:set_env(emquest, evidence_wiki_url,
                        "http://localhost:19622/w/api.php"),
    application:set_env(emquest, mock_wiki_slow, false),
    Config.

end_per_testcase(_Case, _Config) ->
    cowboy:stop_listener(ev_query_listener),
    cowboy:stop_listener(ev_wiki_listener),
    application:unset_env(emquest, evidence_wiki_url),
    application:unset_env(emquest, mock_wiki_slow),
    application:unset_env(emquest, mock_wiki_busy),
    ok.

unique(Prefix) ->
    <<Prefix/binary, (integer_to_binary(erlang:unique_integer([positive])))/binary>>.

post(Q) ->
    Body = iolist_to_binary(json:encode(#{<<"query">> => Q})),
    {ok, {{_, 200, _}, _, Resp}} =
        httpc:request(post,
            {"http://localhost:19621/query", [], "application/json", Body},
            [{timeout, 30000}], [{body_format, binary}]),
    Resp.

last_pos(Bin, Pat) ->
    case binary:matches(Bin, Pat) of
        [] -> none;
        Ms -> element(1, lists:last(Ms))
    end.

evidence_after_reorder(_Config) ->
    Resp = post(unique(<<"tour eiffel probe ">>)),
    R = last_pos(Resp, <<"\"type\":\"reorder\"">>),
    E = last_pos(Resp, <<"\"type\":\"evidence\"">>),
    true = is_integer(R),
    true = is_integer(E) andalso E > R,
    {match, _} = re:run(Resp, <<"\"source\":\"wikipedia\"">>),
    {match, _} = re:run(Resp, <<"324">>),
    ok.

evidence_on_slow_wiki(_Config) ->
    application:set_env(emquest, mock_wiki_slow, true),
    T0 = erlang:monotonic_time(millisecond),
    Resp = post(unique(<<"tour eiffel slow ">>)),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    true = Elapsed < 7500,
    {match, _} = re:run(Resp, <<"\"type\":\"evidence\"">>),
    ok.

evidence_on_cached_replay(_Config) ->
    Q = unique(<<"tour eiffel cached ">>),
    Items = [#{<<"url">> => <<"http://example.com/eiffel">>,
               <<"label">> => <<"Tour Eiffel">>,
               <<"value">> => <<"La tour Eiffel mesure 324 metres de hauteur au total.">>}],
    case catch em_cache:put_in_cache(Q, Items, 60) of
        {'EXIT', _} -> {skip, no_cache};
        _ -> cached_case(Q)
    end.

cached_case(Q) ->
    Resp = post(Q),
    R = last_pos(Resp, <<"\"type\":\"reorder\"">>),
    E = last_pos(Resp, <<"\"type\":\"evidence\"">>),
    true = is_integer(R),
    true = is_integer(E) andalso E > R,
    ok.

%% Raw disco items nest their text under `properties'; the live path must
%% rank the normalised items so evidence keeps the item-derived candidates.
evidence_from_raw_items(_Config) ->
    Raw = #{0 => #{<<"properties">> =>
                       #{<<"url">> => <<"http://example.com/eiffel">>,
                         <<"title">> => <<"Tour Eiffel">>,
                         <<"resume">> => <<"La tour Eiffel mesure 324 metres de hauteur au total.">>}}},
    Items = emquest_handler:ranked_items([0, 99], Raw),
    1 = length(Items),
    Entries = emquest_evidence:build(<<"tour eiffel hauteur">>, Items, disabled,
                                     erlang:monotonic_time(millisecond) + 100),
    true = lists:any(fun(#{url := U}) -> U =:= <<"http://example.com/eiffel">> end,
                     Entries),
    ok.

%% Query and evidence both cached: the stream must not wait on Wikipedia.
cached_evidence_skips_wiki(_Config) ->
    application:set_env(emquest, mock_wiki_slow, true),
    Q = unique(<<"tour eiffel evcached ">>),
    Items = [#{<<"url">> => <<"http://example.com/eiffel">>,
               <<"label">> => <<"Tour Eiffel">>,
               <<"value">> => <<"La tour Eiffel mesure 324 metres de hauteur au total.">>}],
    Ev = [#{<<"n">> => 1, <<"text">> => <<"cached sentence">>, <<"url">> => <<"http://example.com/x">>,
            <<"title">> => <<"T">>, <<"source">> => <<"example.com">>}],
    case catch em_cache:put_in_cache(Q, Items, 60) of
        {'EXIT', _} -> {skip, no_cache};
        _ ->
            em_cache:put_in_cache(<<"evidence:", Q/binary>>, Ev, 60),
            T0 = erlang:monotonic_time(millisecond),
            Resp = post(Q),
            true = erlang:monotonic_time(millisecond) - T0 < 2000,
            {match, _} = re:run(Resp, <<"cached sentence">>),
            ok
    end.

%% Wikipedia expected but timed out: the (partial) evidence is not cached.
empty_wiki_not_cached(_Config) ->
    application:set_env(emquest, mock_wiki_slow, true),
    Q = unique(<<"tour eiffel nowiki ">>),
    Items = [#{<<"url">> => <<"http://example.com/eiffel">>,
               <<"label">> => <<"Tour Eiffel">>,
               <<"value">> => <<"La tour Eiffel mesure 324 metres de hauteur au total.">>}],
    case catch em_cache:put_in_cache(Q, Items, 60) of
        {'EXIT', _} -> {skip, no_cache};
        _ ->
            Resp = post(Q),
            {match, _} = re:run(Resp, <<"324">>),
            false = is_cached(<<"evidence:", Q/binary>>),
            ok
    end.

%% Two articles, best first (here two searches outvote the meaning), without
%% the off-topic one; positions run on across articles.
wiki_two_articles(_Config) ->
    Cands = emquest_wiki:fetch(<<"soleil">>, erlang:monotonic_time(millisecond) + 4000, fun ?MODULE:encode/2),
    [{<<"Soleil">>, 0}, {<<"Vitesse">>, 1}, {<<"Vitesse">>, 2}] = [{T, P} || #{title := T, pos := P} <- Cands],
    %% without the encoder a title must name the subject
    [<<"Soleil">>] = [T || #{title := T} <- emquest_wiki:fetch(
        <<"soleil">>, erlang:monotonic_time(millisecond) + 4000, fun(_, _) -> error end)],
    ok.

encode(Texts, Limit) when Limit > 0 ->
    {ok, [case T of
              <<"soleil">> -> [1.0, 0.0];
              <<"Vitesse. La", _/binary>> -> [0.9, 0.436];
              <<"Soleil. Une", _/binary>> -> [0.5, 0.866];
              <<"Hors sujet. ">> -> [0.0, 1.0]
          end || T <- Texts]}.

wiki_retries_when_busy(_Config) ->
    application:set_env(emquest, mock_wiki_busy, 1),
    [_ | _] = emquest_wiki:fetch(<<"tour eiffel">>, erlang:monotonic_time(millisecond) + 4000, none),
    0 = application:get_env(emquest, mock_wiki_busy, none),
    ok.

is_cached(Key) ->
    case catch em_cache:get_from_cache(Key) of
        {ok, L} when is_list(L), L =/= [] -> true;
        _ -> false
    end.

-module(emquest_card_SUITE).
-include_lib("common_test/include/ct.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1,
         init_per_testcase/2, end_per_testcase/2]).
-export([card_live/1, card_not_recipe/1, card_cached/1, card_slow/1, card_miss_cached/1,
         card_howto/1, card_facts/1, card_facts_cached/1]).

-define(QPORT, 19631).
-define(RPORT, 19632).
-define(WPORT, 19633).
-define(FPORT, 19634).

all() -> [card_live, card_not_recipe, card_cached, card_slow, card_miss_cached, card_howto,
     card_facts, card_facts_cached].

init_per_suite(Config) ->
    application:ensure_all_started(cowboy),
    application:ensure_all_started(kvex),
    application:ensure_all_started(inets),
    catch application:ensure_all_started(em_cache),
    Config.

end_per_suite(_Config) -> ok.

init_per_testcase(_Case, Config) ->
    emquest_ratelimit:init(),
    {ok, _} = cowboy:start_clear(card_query_listener, [{port, ?QPORT}],
        #{env => #{dispatch => cowboy_router:compile(
            [{'_', [{"/query", emquest_handler, query}]}])}}),
    {ok, _} = cowboy:start_clear(card_recipe_listener, [{port, ?RPORT}],
        #{env => #{dispatch => cowboy_router:compile(
            [{'_', [{'_', mock_recipe_handler, #{}}]}])}}),
    {ok, _} = cowboy:start_clear(card_wiki_listener, [{port, ?WPORT}],
        #{env => #{dispatch => cowboy_router:compile(
            [{'_', [{"/w/api.php", mock_wiki_handler, #{}}]}])}}),
    {ok, _} = cowboy:start_clear(card_facts_listener, [{port, ?FPORT}],
        #{env => #{dispatch => cowboy_router:compile(
            [{'_', [{'_', mock_facts_handler, #{}}]}])}}),
    application:set_env(emquest, facts_wiki_api_url, "http://localhost:19634/w/api.php"),
    application:set_env(emquest, facts_wikidata_api_url, "http://localhost:19634/wd/w/api.php"),
    application:set_env(emquest, mock_facts_hits, 0),
    application:set_env(emquest, evidence_wiki_url, "http://localhost:19633/w/api.php"),
    application:set_env(emquest, guide_marmiton_url,
                        "http://localhost:19632/recettes/recherche.aspx?aqt="),
    application:set_env(emquest, guide_750g_url, "http://localhost:19632/recherche/?q="),
    application:set_env(emquest, guide_wikihow_url, "http://localhost:19632/wikiHowTo?search="),
    application:set_env(emquest, mock_recipe_hits, 0),
    application:set_env(emquest, mock_recipe_slow, false),
    Config.

end_per_testcase(_Case, _Config) ->
    cowboy:stop_listener(card_query_listener),
    cowboy:stop_listener(card_recipe_listener),
    cowboy:stop_listener(card_wiki_listener),
    cowboy:stop_listener(card_facts_listener),
    [application:unset_env(emquest, K)
     || K <- [evidence_wiki_url, guide_marmiton_url, guide_750g_url, guide_wikihow_url,
              mock_recipe_hits, mock_recipe_slow, guide_timeout_ms,
              facts_wiki_api_url, facts_wikidata_api_url, mock_facts_hits]],
    ok.

%% Distinct queries share no cache entry; a card cached by an earlier run of
%% the suite is wiped (em_cache has no delete: overwrite with an empty list).
fresh(Q) ->
    catch em_cache:put_in_cache(<<"card:", Q/binary>>, [], 1),
    Q.

post(Q) ->
    Body = iolist_to_binary(json:encode(#{<<"query">> => Q})),
    {ok, {{_, 200, _}, _, Resp}} =
        httpc:request(post,
            {"http://localhost:19631/query", [], "application/json", Body},
            [{timeout, 30000}], [{body_format, binary}]),
    Resp.

hits() -> application:get_env(emquest, mock_recipe_hits, 0).

pos(Bin, Pat) ->
    case binary:match(Bin, Pat) of
        {P, _} -> P;
        nomatch -> none
    end.

count(Bin, Pat) -> length(binary:matches(Bin, Pat)).

card_live(_Config) ->
    Resp = post(fresh(<<"recette tarte aux fraises">>)),
    1 = count(Resp, <<"\"type\":\"card\"">>),
    {match, _} = re:run(Resp, <<"\"name\":\"Tarte aux fraises\"">>),
    nomatch = re:run(Resp, <<"Tarte au citron">>),
    C = pos(Resp, <<"\"type\":\"card\"">>),
    E = pos(Resp, <<"\"type\":\"evidence\"">>),
    true = is_integer(E) andalso C > E,
    ok.

card_not_recipe(_Config) ->
    %% a card planted under a non-recipe query must never be read
    catch em_cache:put_in_cache(<<"card:pourquoi le ciel est bleu">>,
                                [#{<<"kind">> => <<"recipe">>, <<"name">> => <<"Planted">>}], 60),
    Resp = post(<<"pourquoi le ciel est bleu">>),
    0 = count(Resp, <<"\"type\":\"card\"">>),
    nomatch = re:run(Resp, <<"Planted">>),
    0 = hits(),
    ok.

card_cached(_Config) ->
    Q = fresh(<<"comment faire une tarte aux fraises">>),
    case catch em_cache:put_in_cache(<<"probe">>, [1], 5) of
        {'EXIT', _} -> {skip, no_cache};
        _ ->
            R1 = post(Q),
            1 = count(R1, <<"\"type\":\"card\"">>),
            H = hits(),
            true = H > 0,
            R2 = post(Q),
            1 = count(R2, <<"\"type\":\"card\"">>),
            H = hits(),
            ok
    end.

card_slow(Config) ->
    application:set_env(emquest, mock_recipe_slow, true),
    OldHome = os:getenv("HOME"),
    os:putenv("HOME", ?config(priv_dir, Config)),
    ConfFile = queen:conf_path(),
    ok = filelib:ensure_dir(ConfFile),
    ok = file:write_file(ConfFile, <<"[guide]
timeout_ms = 1500
">>),
    emconf:flush(),
    try
        1500 = emconf:get_int("guide", "timeout_ms", 8000),
        %% The pipeline itself (refused disco connections) takes a few
        %% seconds; the guide runs alongside it and must add at most its own
        %% timeout plus a margin on top of the slower of the two.
        B0 = erlang:monotonic_time(millisecond),
        _ = post(<<"tour eiffel">>),
        Baseline = erlang:monotonic_time(millisecond) - B0,
        T0 = erlang:monotonic_time(millisecond),
        Resp = post(fresh(<<"recette tarte fraises lente">>)),
        Elapsed = erlang:monotonic_time(millisecond) - T0,
        0 = count(Resp, <<"\"type\":\"card\"">>),
        true = Elapsed < max(Baseline, 1500) + 1500,
        ok
    after
        case OldHome of
            false -> os:unsetenv("HOME");
            H -> os:putenv("HOME", H)
        end,
        emconf:flush()
    end.

%% Nothing on the sites names the subject: the miss is remembered, so a repeat
%% neither fetches nor waits for the guide.
card_miss_cached(_Config) ->
    case catch em_cache:put_in_cache(<<"probe">>, [1], 5) of
        {'EXIT', _} -> {skip, no_cache};
        _ ->
            Q = fresh(<<"recette gratin dauphinois">>),
            R1 = post(Q),
            0 = count(R1, <<"\"type\":\"card\"">>),
            H = hits(),
            true = H > 0,
            R2 = post(Q),
            0 = count(R2, <<"\"type\":\"card\"">>),
            H = hits(),
            ok
    end.

%% A tutorial question gets a howto card from wikiHow's HowTo data: the first
%% search result is another task (rejected), the second names the subject
%% through a synonym ("assembler un ordinateur" for "monter un pc").
card_howto(_Config) ->
    Resp = post(fresh(<<"comment monter un pc">>)),
    1 = count(Resp, <<"\"type\":\"card\"">>),
    {match, _} = re:run(Resp, <<"\"kind\":\"howto\"">>),
    {match, _} = re:run(Resp, <<"\"name\":\"Comment assembler un ordinateur\"">>),
    true = pos(Resp, <<"\"tools\":[\"Tournevis\"]">>) =/= none,
    nomatch = re:run(Resp, <<"formater">>),
    true = hits() > 0,
    ok.

%% A question naming a thing gets a spec sheet: the infobox of the article
%% ([1]) merged with its Wikidata item ([2]); the height is in both.
card_facts(_Config) ->
    Resp = post(fresh(<<"tour eiffel">>)),
    1 = count(Resp, <<"\"type\":\"card\"">>),
    {match, _} = re:run(Resp, <<"\"kind\":\"facts\"">>),
    {match, _} = re:run(Resp, <<"\"name\":\"Tour Eiffel\"">>),
    {match, _} = re:run(Resp, <<"\\{(\"sources\":\\[1,2\\],\"text\":\"330 m\"|\"text\":\"330 m\",\"sources\":\\[1,2\\])\\}">>),
    {match, _} = re:run(Resp, <<"\"name\":\"Wikidata\"">>),
    {match, _} = re:run(Resp, <<"Gustave Eiffel">>),
    true = application:get_env(emquest, mock_facts_hits, 0) >= 4,
    ok.

%% The sheet is cached: a repeat fetches nothing.
card_facts_cached(_Config) ->
    case catch em_cache:put_in_cache(<<"probe">>, [1], 5) of
        {'EXIT', _} -> {skip, no_cache};
        _ ->
            Q = fresh(<<"eiffel tour">>),
            R1 = post(Q),
            1 = count(R1, <<"\"type\":\"card\"">>),
            H = application:get_env(emquest, mock_facts_hits, 0),
            R2 = post(Q),
            1 = count(R2, <<"\"type\":\"card\"">>),
            H = application:get_env(emquest, mock_facts_hits, 0),
            ok
    end.

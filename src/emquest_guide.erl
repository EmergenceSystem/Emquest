%%%-------------------------------------------------------------------
%%% @doc emquest_guide - recipe and tutorial cards from schema.org data.
%%%
%%% Search results give links, not the recipe itself. Recipe sites publish
%%% theirs as schema.org JSON-LD (name, ingredients, steps, yield, times),
%%% so for a recipe question ("recette tarte aux fraises", "comment faire
%%% des crepes") the worker reads it from the pages the sites' own searches
%%% (Marmiton, 750g) list: no key, nothing generated, so nothing invented.
%%%
%%% The two sites are searched at once, their first pages fetched in
%%% parallel. The winner is the first page in result order (Marmiton's, then
%%% 750g's) carrying a Recipe whose name or address names the subject. The
%%% check is lexical: the encoder ranks short titles poorly ("Tarte au
%%% citron" closer to "recette tarte aux fraises" than "Tarte aux Fraises").
%%%
%%% A tutorial question ("comment monter un PC", "tuto changer un pneu de
%%% velo") is answered the same way from wikiHow's search and the schema.org
%%% HowTo (steps, supplies, tools, total time) of the articles it lists. The
%%% search is asked with the question's words and, when some have a known
%%% synonym, with those too ("monter pc" -> "assembler ordinateur"): wikiHow
%%% titles its articles in its own words.
%%%
%%% A question naming a thing ("f40", "fiche technique du Rafale") gets a spec
%%% sheet from Wikipedia and Wikidata instead (`emquest_facts'), through the
%%% same worker, deadline and fetcher.
%%%
%%% Port of kobold's `kobold_guide'. The worker is
%%% started with `start/1' and collected with `await/2', like
%%% `emquest_wiki'.
%%% @end
%%%-------------------------------------------------------------------
-module(emquest_guide).

-export([start/1, await/2, find/2,
         kind/1, base_kind/1, is_recipe/1, is_howto/1, topic/1, synonym_topic/1, relevant/2,
         parse_marmiton/1, parse_750g/1, parse_wikihow/1, parse_recipe/2, parse_howto/2,
         duration/1, allowed/1, clean/1]).
%% Test hook: run an arbitrary fun in the worker.
-export([start_with/1]).

-type card() :: #{binary() => term()}.
-type handle() :: {reference(), pid()}.
-export_type([card/0, handle/0]).

-define(MARMITON_URL, "https://www.marmiton.org/recettes/recherche.aspx?aqt=").
-define(G750_URL, "https://www.750g.com/recherche/?q=").
-define(WIKIHOW_URL, "https://fr.wikihow.com/wikiHowTo?search=").
-define(FACTS_WIKI_URL, "https://fr.wikipedia.org/w/api.php").
-define(FACTS_WIKIDATA_URL, "https://www.wikidata.org/w/api.php").
-define(USER_AGENT, "Emquest/1.0 (+https://emergence.roques.me)").
%% Result pages tried at most, from each site's search.
-define(SITE_PAGES, 3).
%% Redirects followed at most, each hop checked against the allow-list.
-define(MAX_REDIRECTS, 3).
-define(MAX_PAGE_BYTES, 2 * 1024 * 1024).
%% The search gives up this long (ms) before the caller's deadline, so that
%% the caller still collects the answer instead of timing out beside it.
-define(RESERVE, 150).
%% Words that frame a question without naming its subject (normalised).
-define(FRAMING, [<<"recette">>, <<"recettes">>, <<"tuto">>, <<"tutos">>, <<"tutoriel">>,
                  <<"tutoriels">>, <<"guide">>, <<"etape">>, <<"etapes">>, <<"facile">>,
                  <<"faciles">>, <<"simple">>, <<"simples">>, <<"rapide">>, <<"rapides">>,
                  <<"maison">>, <<"complet">>, <<"complete">>, <<"debutant">>, <<"debutants">>,
                  <<"soi-meme">>, <<"meme">>, <<"comment">>, <<"faire">>, <<"pas">>]).
%% Title words that add nothing to a tutorial's task (normalised).
-define(FILLER, [<<"votre">>, <<"vos">>, <<"mon">>, <<"mes">>, <<"ton">>, <<"tes">>, <<"notre">>,
                 <<"nos">>, <<"soi">>, <<"sans">>, <<"tout">>, <<"tous">>, <<"toute">>, <<"toutes">>,
                 <<"tres">>, <<"plus">>, <<"bien">>, <<"meilleur">>, <<"meilleure">>, <<"images">>,
                 <<"photos">>, <<"wikihow">>, <<"propre">>]).
%% Title words that make another task when the question does not say them
%% ("monter un PC" is not "monter votre ordinateur portable").
-define(QUALIFIERS, [<<"portable">>, <<"virtuel">>, <<"virtuelle">>]).
%% Two-letter words that name a subject ("monter un PC").
-define(SHORT_SUBJECTS, [<<"pc">>, <<"tv">>]).
%% Title words beyond the subject a tutorial may have.
-define(MAX_EXTRA, 2).
%% A tutorial has this many steps at least.
-define(MIN_STEPS, 2).
%% A step longer than this (characters) is titled by its first sentence when
%% that one is at most ?STEP_TITLE long.
-define(LONG_STEP, 200).
-define(STEP_TITLE, 140).

%%--------------------------------------------------------------------
%% Worker
%%--------------------------------------------------------------------

%% @doc Start the search for Query; `disabled' when `[guide] enabled' is
%% off or Query is no recipe, tutorial or thing question (nothing is
%% fetched then).
-spec start(binary()) -> handle() | disabled.
start(Query) ->
    case kind(Query) =/= none andalso emconf:get_bool("guide", "enabled", true) of
        true ->
            Deadline = erlang:monotonic_time(millisecond)
                           + emconf:get_int("guide", "timeout_ms", 8000),
            start_with(fun() ->
                           find(Query, #{fetch => fun(Url) -> http_fetch(Url, Deadline) end,
                                         deadline => Deadline})
                       end);
        false -> disabled
    end.

%% @doc Run Fun in a worker; its result is sent to the handle's alias.
-spec start_with(fun(() -> {ok, card()} | none)) -> handle().
start_with(Fun) ->
    Ref = alias([reply]),
    Pid = spawn(fun() ->
                    R = try Fun() catch _:_ -> none end,
                    Ref ! {guide, Ref, R}
                end),
    {Ref, Pid}.

%% @doc Wait until Deadline (erlang:monotonic_time(millisecond)); `none' on
%% timeout, where the worker is killed. The alias is dropped afterwards, so
%% a late answer is discarded and no message stays in the mailbox.
-spec await(handle() | disabled, integer()) -> {ok, card()} | none.
await(disabled, _Deadline) -> none;
await({Ref, Pid}, Deadline) ->
    Wait = erlang:max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {guide, Ref, R} ->
            unalias(Ref),
            R
    after Wait ->
        exit(Pid, kill),
        unalias(Ref),
        %% an answer may have landed between the timeout and unalias/1
        receive {guide, Ref, Late} -> Late after 0 -> none end
    end.

%%--------------------------------------------------------------------
%% Finding one
%%--------------------------------------------------------------------

%% @doc The card for a recipe, tutorial or thing question, `none' otherwise. Fetch
%% (Url -> {ok, Html} | error) is injected; Deadline is an absolute
%% erlang:monotonic_time(millisecond) value.
-spec find(binary(), #{fetch := fun((binary()) -> {ok, binary()} | error),
                       deadline := integer()}) -> {ok, card()} | none.
find(Query, #{fetch := Fetch, deadline := Deadline} = Opts) ->
    case kind(Query) of
        facts -> emquest_facts:find(Query, Opts);
        _ -> find_guide(Query, Fetch, Deadline)
    end.

find_guide(Query, Fetch, Deadline) ->
    case kinds(Query) of
        [] -> none;
        Kinds ->
            Stop = Deadline - ?RESERVE,
            Topic = topic(Query),
            %% in order: a relevant recipe is preferred to a tutorial
            Sites = [{Kind, Url, Parse} || Kind <- Kinds, {Url, Parse} <- searches(Kind, Query, Topic)],
            Self = self(),
            Tag = make_ref(),
            Pids = [spawn_link(fun() ->
                                   Self ! {Tag, I, site_card(Fetch, Kind, Url, Parse, Topic, Stop)}
                               end)
                    || {I, {Kind, Url, Parse}} <- lists:enumerate(Sites)],
            try first_site(Tag, length(Sites), 1, Stop)
            after
                [kill_linked(P) || P <- Pids],
                flush(Tag)
            end
    end.

%% The kinds of guide a question may be answered with, in order of
%% preference. "comment faire un noeud de cravate" is a recipe question by
%% form but may be a tutorial one: both are searched.
kinds(Question) ->
    case kind(Question) of
        none -> [];
        facts -> [];
        howto -> [howto];
        recipe ->
            case ambiguous(Question) of
                true -> [recipe, howto];
                false -> [recipe]
            end
    end.

%% "comment faire un/une/des/... X" without the word "recette".
ambiguous(Question) ->
    N = norm(Question),
    re:run(N, "\\brecettes?\\b", [unicode]) =:= nomatch
        andalso re:run(N, "\\bcomment (?:on )?(?:fai[st]|faire) (?:un|une|des|du|de|le|la|les|l')",
                       [unicode]) =/= nomatch.

%% The searches of a kind, in result order: Marmiton then 750g for a recipe;
%% wikiHow with the question's words then with their synonyms for a tutorial.
searches(Kind, Query, Topic) ->
    Term = uri_string:quote(case Topic of
                                none -> string:trim(Query);
                                T -> T
                            end),
    case Kind of
        recipe ->
            [{<<(base(guide_marmiton_url, ?MARMITON_URL))/binary, Term/binary>>, fun parse_marmiton/1},
             {<<(base(guide_750g_url, ?G750_URL))/binary, Term/binary>>, fun parse_750g/1}];
        howto ->
            Wh = base(guide_wikihow_url, ?WIKIHOW_URL),
            Syn = case synonym_topic(Query) of
                      none -> [];
                      T2 -> [{<<Wh/binary, (uri_string:quote(T2))/binary>>, fun parse_wikihow/1}]
                  end,
            [{<<Wh/binary, Term/binary>>, fun parse_wikihow/1} | Syn]
    end.

%% The first site, in order, that answered with a card. A site that has not
%% answered by Stop is given up; a later site's answer already waits in the
%% mailbox by then.
first_site(_Tag, N, I, _Stop) when I > N -> none;
first_site(Tag, N, I, Stop) ->
    receive
        {Tag, I, {ok, Card}} -> {ok, Card};
        {Tag, I, none} -> first_site(Tag, N, I + 1, Stop)
    after erlang:max(0, Stop - erlang:monotonic_time(millisecond)) ->
        first_site(Tag, N, I + 1, Stop)
    end.

site_card(Fetch, Kind, SearchUrl, Parse, Topic, Stop) ->
    try Fetch(SearchUrl) of
        {ok, Html} -> first_card(lists:sublist(candidates(Kind, Parse(Html), Topic), ?SITE_PAGES),
                                 Fetch, Kind, Topic, Stop);
        _ -> none
    catch _:_ -> none
    end.

%% wikiHow's search lists its results in no useful order (the article that
%% fits may come 7th), so a tutorial's candidates are the links whose address
%% already names the subject; recipe sites rank theirs, which are kept as is.
candidates(howto, Urls, Topic) when Topic =/= none ->
    [U || U <- Urls, relevant(#{<<"kind">> => <<"howto">>, <<"url">> => U}, Topic)];
candidates(_, Urls, _) -> Urls.

%% All pages fetched at once; the answers are read in result order, so a
%% later page answering first does not win.
first_card(Urls, Fetch, Kind, Topic, Stop) ->
    Self = self(),
    Tag = make_ref(),
    Pids = [spawn_link(fun() ->
                      R = try
                              {ok, Html} = Fetch(U),
                              {ok, Card} = parse_card(Kind, Html, U),
                              true = relevant(Card, Topic),
                              {ok, Card}
                          catch _:_ -> none
                          end,
                      Self ! {Tag, U, R}
                  end) || U <- Urls],
    try pick(Urls, Tag, Stop)
    after
        [kill_linked(P) || P <- Pids],
        flush(Tag)
    end.

%% Fetchers are linked to their caller (they die with it); unlink first so
%% killing one does not take the caller down.
kill_linked(P) ->
    unlink(P),
    exit(P, kill).

%% Drop the answers that came after the winner, so nothing stays in the
%% caller's mailbox.
flush(Tag) ->
    receive
        {Tag, _, _} -> flush(Tag)
    after 0 -> ok
    end.

pick([], _Tag, _Stop) -> none;
pick([U | Rest], Tag, Stop) ->
    receive
        {Tag, U, {ok, Card}} -> {ok, Card};
        {Tag, U, none} -> pick(Rest, Tag, Stop)
    after erlang:max(0, Stop - erlang:monotonic_time(millisecond)) -> none
    end.

%%--------------------------------------------------------------------
%% Which questions, which subject
%%--------------------------------------------------------------------

%% @doc recipe, howto, facts (a question naming a thing, unless `[guide]
%% facts' is off) or none. A recipe question is never a tutorial one, and
%% neither is a facts one.
-spec kind(binary()) -> recipe | howto | facts | none.
kind(Question) ->
    case base_kind(Question) of
        none ->
            case emconf:get_bool("guide", "facts", true) andalso emquest_facts:wanted(Question) of
                true -> facts;
                false -> none
            end;
        Kind -> Kind
    end.

%% @doc recipe, howto or none: the questions answered from recipe and
%% tutorial sites.
-spec base_kind(binary()) -> recipe | howto | none.
base_kind(Question) ->
    case {is_recipe(Question), is_howto(Question)} of
        {true, _} -> recipe;
        {false, true} -> howto;
        _ -> none
    end.

%% @doc Whether Question asks for a recipe ("recette ...", "comment faire
%% des ...").
-spec is_recipe(binary()) -> boolean().
is_recipe(Question) ->
    re:run(norm(Question),
           "\\brecettes?\\b"
           "|\\bcomment (?:on )?(?:fai[st]|faire|prepar\\w*|cuisin\\w*|reussi\\w*) "
           "(?:un|une|des|du|de|le|la|les|l')",
           [unicode]) =/= nomatch.

%% @doc A tutorial question: "tuto ...", "etape par etape", or "comment"
%% followed by an action ("comment monter un PC"), not by an explanation
%% ("comment fonctionne ...", "comment s'appelle ...", "comment est ...").
-spec is_howto(binary()) -> boolean().
is_howto(Question) ->
    N = norm(Question),
    re:run(N, "\\b(?:tutos?|tutoriels?|etape par etape|pas a pas)\\b", [unicode]) =/= nomatch
        orelse re:run(N, "^\\s*(?:et\\s+)?comment\\s+(?:on\\s+|faire\\s+pour\\s+|je\\s+(?:peux\\s+|dois\\s+)?)?"
                         "(?!fonctionn|march|s'appel|appel|est\\b|sont\\b|etai|va\\b|vont\\b|dit\\b"
                         "|ca\\b|cela\\b|savoir|expliqu|se fait|se passe|il\\b|elle\\b|ils\\b|elles\\b"
                         "|on\\b|faire\\b)[a-z]",
                      [unicode]) =/= nomatch.

%% @doc The subject a question names, without its frame ("recette tarte aux
%% fraises" -> "tarte fraises"), or none ("et la recette ?").
-spec topic(binary()) -> binary() | none.
topic(Question) ->
    case topic_words(Question) of
        [] -> none;
        Ws -> iolist_to_binary(lists:join(<<" ">>, Ws))
    end.

topic_words(Question) ->
    [W || W <- terms(Question), not lists:member(norm(W), ?FRAMING)].

%% The words of Text that carry meaning (lowercased, in order, once each):
%% the search terms, plus the short subjects the encoder's filter drops.
terms(Text) ->
    Raw = re:split(string:lowercase(Text), "[^\\p{L}\\p{N}]+", [unicode, ucp, {return, binary}]),
    dedup([W || W <- Raw, emquest_evidence:words(W) =/= [] orelse lists:member(W, ?SHORT_SUBJECTS)], []).

%%--------------------------------------------------------------------
%% Relevance
%%--------------------------------------------------------------------

%% @doc Whether the card's name or address names the subject: every subject
%% word (by its first 4 letters) appears in them, all but one when the
%% subject has 4 words or more. A tutorial's title may have 2 words at most
%% beyond the subject, and its words may be synonyms of the subject's
%% ("remplacer" for "changer"). No subject accepts any card.
-spec relevant(card(), binary() | none) -> boolean().
relevant(_Card, none) -> true;
relevant(Card, Topic) ->
    Stems = lists:usort([stem(W) || W <- binary:split(Topic, <<" ">>, [global, trim_all])]),
    Url = case maps:get(<<"url">>, Card, <<>>) of
              U when is_binary(U) -> U;
              _ -> <<>>
          end,
    Path = case uri_string:parse(Url) of
               #{path := P} when is_binary(P) -> uri_string:unquote(P);
               _ -> <<>>
           end,
    Name = case maps:get(<<"name">>, Card, <<>>) of
               N when is_binary(N) -> N;
               _ -> <<>>
           end,
    Words = [norm(W) || W <- re:split(<<Name/binary, " ", Path/binary>>,
                                      "[^\\p{L}\\p{N}]+", [unicode, ucp, {return, binary}]),
                        W =/= <<>>],
    Kind = card_kind(Card),
    Missing = length([S || S <- Stems, not lists:any(fun(W) -> matches(Kind, W, S) end, Words)]),
    (Missing =:= 0 orelse (length(Stems) >= 4 andalso Missing =< 1))
        andalso (Kind =:= recipe orelse (extra_words(Name, Stems) =< ?MAX_EXTRA
                                         andalso not qualified(Name, Stems))).

card_kind(#{<<"kind">> := <<"howto">>}) -> howto;
card_kind(_) -> recipe.

qualified(Name, Stems) ->
    lists:any(fun(W) -> lists:member(norm(W), ?QUALIFIERS)
                            andalso not lists:any(fun(S) -> matches(howto, norm(W), S) end, Stems)
              end, terms(Name)).

%% Words of a tutorial's title beyond the subject: "Comment monter un PC
%% virtuel sur votre peripherique USB" is another task than "monter un PC".
%% Recipe titles are left alone: they often describe the dish at length.
extra_words(Name, Stems) ->
    Ws = [N || W <- terms(Name),
               N <- [norm(W)],
               string:length(N) >= 3,
               re:run(N, "^[0-9]+$") =:= nomatch,
               not lists:member(N, ?FRAMING ++ ?FILLER),
               not lists:any(fun(S) -> matches(howto, N, S) end, Stems)],
    length(Ws).

stem(W) -> string:slice(norm(W), 0, 4).

%% Whether title word W stands for subject stem S: it starts with S (a
%% tutorial's also with the stem of one of S's few synonyms).
matches(recipe, W, S) -> string:prefix(W, S) =/= nomatch;
matches(howto, W, S) -> lists:any(fun(Alt) -> string:prefix(W, Alt) =/= nomatch end, alternatives(S)).

alternatives(S) ->
    case [G || G <- synonyms(), lists:member(S, G)] of
        [G | _] -> G;
        [] -> [S]
    end.

%% Stems of words tutorial titles use for one another. Few and safe: a wrong
%% one passes another task off as the one asked.
synonyms() -> [[stem(W) || W <- Group] || Group <- synonym_words()].

synonym_words() ->
    [[<<"changer">>, <<"remplacer">>],
     [<<"monter">>, <<"assembler">>, <<"construire">>],
     [<<"reparer">>, <<"depanner">>],
     [<<"nettoyer">>, <<"laver">>],
     [<<"noeud">>, <<"nouer">>],
     [<<"planter">>, <<"cultiver">>],
     [<<"pc">>, <<"ordinateur">>, <<"ordi">>],
     [<<"velo">>, <<"bicyclette">>],
     [<<"voiture">>, <<"automobile">>],
     [<<"cablage">>, <<"cable">>, <<"brancher">>, <<"branchez">>, <<"connecteur">>, <<"connecter">>]].

%% @doc The subject in synonyms: each word with a synonym replaced by the
%% first other word of its group ("monter pc" -> "assembler ordinateur");
%% none when no word has one.
-spec synonym_topic(binary()) -> binary() | none.
synonym_topic(Question) ->
    Words = topic_words(Question),
    Alt = [case [G || G <- synonym_words(), lists:member(stem(W), [stem(X) || X <- G])] of
               [G | _] ->
                   case [X || X <- G, stem(X) =/= stem(W)] of
                       [X | _] -> X;
                       [] -> W
                   end;
               [] -> W
           end || W <- Words],
    case Alt =:= Words orelse Words =:= [] of
        true -> none;
        false -> iolist_to_binary(lists:join(<<" ">>, Alt))
    end.

%%--------------------------------------------------------------------
%% Fetching
%%--------------------------------------------------------------------

%% @doc Whether Url may be fetched: https (http only when the configured
%% base URL is http, as in tests), on the host of one of the three base URLs
%% (a `www.' prefix optional), on its port.
-spec allowed(binary()) -> boolean().
allowed(Url) when is_binary(Url) ->
    case uri_string:parse(Url) of
        #{scheme := S0, host := H0} = M ->
            S = string:lowercase(S0),
            H = string:lowercase(H0),
            Port = maps:get(port, M, default_port(S)),
            lists:any(fun({BS, BHs, BPort}) ->
                          S =:= BS andalso Port =:= BPort andalso lists:member(H, BHs)
                      end, origins());
        _ -> false
    end;
allowed(_) -> false.

%% {Scheme, [Host], Port} of each configured base URL; a `www.' host is
%% also accepted without it.
origins() ->
    lists:flatmap(
      fun(Base) ->
          case uri_string:parse(Base) of
              #{scheme := S0, host := H0} = M ->
                  S = string:lowercase(S0),
                  H = string:lowercase(H0),
                  Hs = case H of
                           <<"www.", Rest/binary>> -> [H, Rest];
                           _ -> [H]
                       end,
                  [{S, Hs, maps:get(port, M, default_port(S))}];
              _ -> []
          end
      end, [base(guide_marmiton_url, ?MARMITON_URL), base(guide_750g_url, ?G750_URL),
            base(guide_wikihow_url, ?WIKIHOW_URL),
            base(facts_wiki_api_url, ?FACTS_WIKI_URL), base(facts_wikidata_api_url, ?FACTS_WIKIDATA_URL)]).

default_port(<<"https">>) -> 443;
default_port(<<"http">>) -> 80;
default_port(_) -> 0.

%% The configured search base URL (app env, overridden in tests).
base(Key, Default) ->
    unicode:characters_to_binary(application:get_env(emquest, Key, Default)).

%% The origin of a base URL ("https://www.marmiton.org"), for result links.
origin(Key, Default) ->
    case uri_string:parse(base(Key, Default)) of
        #{scheme := S, host := H} = M ->
            Port = case maps:find(port, M) of
                       {ok, P} -> <<":", (integer_to_binary(P))/binary>>;
                       error -> <<>>
                   end,
            <<S/binary, "://", H/binary, Port/binary>>;
        _ -> <<>>
    end.

%% GET Url within Deadline: every hop (at most ?MAX_REDIRECTS redirects, by
%% hand) must be allowed/1, HTML or JSON only, at most 2 MB. Runs in the caller's
%% process; its httpc messages die with it. `Connection: close' keeps a killed
%% fetcher from leaving a queued request on a shared session (httpc_manager
%% would crash retrying it).
-spec http_fetch(binary(), integer()) -> {ok, binary()} | error.
http_fetch(Url, Deadline) ->
    try fetch_follow(Url, ?MAX_REDIRECTS, Deadline)
    catch _:_ -> error
    end.

fetch_follow(Url, Left, Deadline) ->
    case allowed(Url) of
        false -> error;
        true ->
            case stream_get(Url, Deadline) of
                {ok, Body} -> {ok, Body};
                {redirect, Loc} when Left > 0 ->
                    case uri_string:resolve(unicode:characters_to_binary(Loc), Url) of
                        Next when is_binary(Next) -> fetch_follow(Next, Left - 1, Deadline);
                        _ -> error
                    end;
                _ -> error
            end
    end.

stream_get(Url, Deadline) ->
    T = emquest_wiki:remaining(Deadline, erlang:monotonic_time(millisecond)),
    L = unicode:characters_to_list(Url),
    {ok, Ref} = httpc:request(get, {L, [{"user-agent", ?USER_AGENT}, {"connection", "close"}]},
                              [{timeout, T}, {connect_timeout, T}, {autoredirect, false}]
                                  ++ ssl_opts(L),
                              [{sync, false}, {stream, self}, {body_format, binary}]),
    stream_loop(Ref, [], 0, Deadline).

stream_loop(Ref, Acc, Size, Deadline) ->
    T = erlang:max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {http, {Ref, stream_start, Headers}} ->
            CT = proplists:get_value("content-type", Headers, ""),
            Len = try list_to_integer(proplists:get_value("content-length", Headers, "0"))
                  catch _:_ -> 0 end,
            case acceptable_body(CT, Len) of
                true -> stream_loop(Ref, Acc, Size, Deadline);
                false -> abort(Ref)
            end;
        {http, {Ref, stream, Bin}} ->
            Size1 = Size + byte_size(Bin),
            case Size1 > ?MAX_PAGE_BYTES of
                true -> abort(Ref);
                false -> stream_loop(Ref, [Bin | Acc], Size1, Deadline)
            end;
        {http, {Ref, stream_end, _}} ->
            {ok, iolist_to_binary(lists:reverse(Acc))};
        {http, {Ref, {{_, Code, _}, Headers, _}}} when Code =:= 301; Code =:= 302; Code =:= 303;
                                                       Code =:= 307; Code =:= 308 ->
            case proplists:get_value("location", Headers) of
                undefined -> error;
                Loc -> {redirect, Loc}
            end;
        {http, {Ref, _}} -> error
    after T ->
        abort(Ref)
    end.

abort(Ref) ->
    _ = httpc:cancel_request(Ref),
    error.

acceptable_body(ContentType, Size) ->
    CT = string:trim(string:lowercase(unicode:characters_to_list(ContentType))),
    (lists:prefix("text/html", CT) orelse lists:prefix("application/json", CT))
        andalso Size =< ?MAX_PAGE_BYTES.

%% TLS: verify the peer against the system CA store and match the hostname.
ssl_opts(Url) ->
    case uri_string:parse(Url) of
        #{scheme := Scheme, host := Host} ->
            case string:lowercase(Scheme) of
                "https" ->
                    [{ssl, [{verify, verify_peer},
                            {cacerts, public_key:cacerts_get()},
                            {server_name_indication, Host},
                            {customize_hostname_check,
                             [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}]}];
                _ -> []
            end;
        _ -> []
    end.

%%--------------------------------------------------------------------
%% Search results
%%--------------------------------------------------------------------

%% @doc Recipe links of Marmiton's search page, in order.
-spec parse_marmiton(binary()) -> [binary()].
parse_marmiton(Html) ->
    Origin = origin(guide_marmiton_url, ?MARMITON_URL),
    links(Html, "href=\"(?:" ++ re_escape(Origin) ++ ")?(/recettes/recette_[^\"]+\\.aspx)\"", Origin).

%% @doc Recipe links of 750g's search page ("...-r<id>.htm"), in order.
-spec parse_750g(binary()) -> [binary()].
parse_750g(Html) ->
    Origin = origin(guide_750g_url, ?G750_URL),
    links(Html, "href=\"(?:" ++ re_escape(Origin) ++ ")?(/[^\"]+-r[0-9]+\\.htm)\"", Origin).

%% @doc Article links of wikiHow's search page: one path segment with dashes
%% ("/assembler-un-ordinateur"), not special pages.
-spec parse_wikihow(binary()) -> [binary()].
parse_wikihow(Html) ->
    Origin = origin(guide_wikihow_url, ?WIKIHOW_URL),
    links(Html, "href=\"" ++ re_escape(Origin) ++ "(/[^\"?#/:.]+-[^\"?#/:.]+)\"", Origin).

links(Html, Re, Origin) ->
    case re:run(Html, Re, [global, {capture, all_but_first, binary}]) of
        nomatch -> [];
        {match, Ms} -> dedup([<<Origin/binary, P/binary>> || [P] <- Ms], [])
    end.

re_escape(B) ->
    re:replace(binary_to_list(B), "[.\\\\+*?\\[^\\]$(){}=!<>|:\\-#/]", "\\\\&",
               [global, {return, list}]).

dedup([], Acc) -> lists:reverse(Acc);
dedup([U | Rest], Acc) ->
    case lists:member(U, Acc) of
        true -> dedup(Rest, Acc);
        false -> dedup(Rest, [U | Acc])
    end.

%%--------------------------------------------------------------------
%% schema.org Recipe
%%--------------------------------------------------------------------

%% @doc The first JSON-LD Recipe of the page with ingredients and steps, as
%% a card (binary keys, `url' and `site' from Url).
-spec parse_recipe(binary(), binary()) -> {ok, card()} | none.
parse_recipe(Html, Url) -> parse_card(recipe, Html, Url).

%% @doc The first JSON-LD HowTo of the page with at least 2 steps, as a card.
-spec parse_howto(binary(), binary()) -> {ok, card()} | none.
parse_howto(Html, Url) -> parse_card(howto, Html, Url).

parse_card(Kind, Html, Url) ->
    Type = case Kind of
               recipe -> <<"Recipe">>;
               howto -> <<"HowTo">>
           end,
    Blocks = case re:run(Html, "<script[^>]*application/ld\\+json[^>]*>(.*?)</script>",
                         [global, dotall, caseless, {capture, all_but_first, binary}]) of
                 nomatch -> [];
                 {match, Ms} -> [B || [B] <- Ms]
             end,
    Cards = [C || B <- Blocks,
                  Json <- [decode(string:trim(B))],
                  Node <- ld_nodes(Json),
                  has_type(Node, Type),
                  {ok, C} <- [card(Kind, Node)]],
    case Cards of
        [C | _] -> {ok, C#{<<"url">> => Url, <<"site">> => host(Url)}};
        [] -> none
    end.

decode(Bin) ->
    try thoas:decode(Bin) of
        {ok, Json} -> Json;
        _ -> undefined
    catch _:_ -> undefined
    end.

%% Every object of a JSON-LD document: top-level lists, @graph and mainEntity
%% unfolded.
ld_nodes(L) when is_list(L) -> lists:flatmap(fun ld_nodes/1, L);
ld_nodes(M) when is_map(M) ->
    [M | lists:flatmap(fun(K) -> ld_nodes(maps:get(K, M, [])) end,
                       [<<"@graph">>, <<"mainEntity">>])];
ld_nodes(_) -> [].

has_type(#{<<"@type">> := T}, T) -> true;
has_type(#{<<"@type">> := Ts}, T) when is_list(Ts) -> lists:member(T, Ts);
has_type(_, _) -> false.

card(howto, N) ->
    {Steps, Sections} = steps_and_sections(maps:get(<<"step">>, N, [])),
    case length(Steps) >= ?MIN_STEPS of
        true ->
            Base = with_sections(#{<<"kind">> => <<"howto">>, <<"name">> => title(N),
                                   <<"steps">> => Steps}, Sections),
            Listed = [{<<"supplies">>, names(maps:get(<<"supply">>, N, []))},
                      {<<"tools">>, names(maps:get(<<"tool">>, N, []))}],
            Base1 = lists:foldl(fun({_, []}, Acc) -> Acc;
                                   ({K, L}, Acc) -> Acc#{K => L}
                                end, Base, Listed),
            Card = case duration(text(maps:get(<<"totalTime">>, N, <<>>))) of
                       undefined -> Base1;
                       D -> Base1#{<<"total_time">> => D}
                   end,
            {ok, Card};
        false -> none
    end;
card(recipe, N) ->
    Ingredients = names(maps:get(<<"recipeIngredient">>, N, [])),
    {Steps, Sections} = steps_and_sections(maps:get(<<"recipeInstructions">>, N, [])),
    case {Ingredients, Steps} of
        {[_ | _], [_ | _]} ->
            Base = #{<<"kind">> => <<"recipe">>, <<"name">> => title(N),
                     <<"ingredients">> => Ingredients, <<"steps">> => Steps},
            {ok, optional(N, with_sections(Base, Sections))};
        _ -> none
    end.

with_sections(Card, []) -> Card;
with_sections(Card, Sections) -> Card#{<<"sections">> => Sections}.

optional(N, Card) ->
    Vals = [{K, V} || {K, V} <- [{<<"yield">>, yield(maps:get(<<"recipeYield">>, N, null))},
                                 {<<"total_time">>, duration(text(maps:get(<<"totalTime">>, N, <<>>)))},
                                 {<<"prep_time">>, duration(text(maps:get(<<"prepTime">>, N, <<>>)))},
                                 {<<"cook_time">>, duration(text(maps:get(<<"cookTime">>, N, <<>>)))}],
                      V =/= undefined],
    maps:merge(Card, maps:from_list(Vals)).

title(N) ->
    strip_seo(clean(text(maps:get(<<"name">>, N, maps:get(<<"headline">>, N, <<>>))))).

%% Marmiton titles end with " : la meilleure recette", wikiHow's with
%% " (avec images) - wikiHow", and often ": 13 etapes" / "en 7 etapes". French
%% typography puts a no-break space (U+00A0, U+202F) before the colon.
strip_seo(Name) ->
    Sp = "[ \\t\\x{A0}\\x{202F}]*",
    Strip = fun(N, Re) -> re:replace(N, Re, <<>>, [caseless, unicode, {return, binary}]) end,
    N1 = Strip(Name, Sp ++ ":" ++ Sp ++ "la meilleure recette" ++ Sp ++ "$"),
    N2 = Strip(N1, Sp ++ "[-|\\x{2013}]" ++ Sp ++ "wikiHow" ++ Sp ++ "$"),
    N3 = Strip(N2, Sp ++ "\\(avec images\\)" ++ Sp ++ "$"),
    N4 = Strip(N3, Sp ++ "(?::|\\ben\\b)" ++ Sp ++ "[0-9]+" ++ Sp ++ "[eé]tapes?" ++ Sp ++ "$"),
    string:trim(N4).

%% Ingredients: strings or objects with a name.
names(X) ->
    [C || Item <- as_list(X),
          T <- [case Item of
                    B when is_binary(B) -> B;
                    #{<<"name">> := B} when is_binary(B) -> B;
                    _ -> <<>>
                end],
          C <- [clean(T)], C =/= <<>>].

%% {all steps in order, sections}: sections ([] when none) are HowToSection
%% objects with a name; their steps are part of all steps too.
steps_and_sections(X) ->
    Items = as_list(X),
    Sections = [#{<<"name">> => clean(Name), <<"steps">> => joined(steps(Els))}
                || #{<<"@type">> := <<"HowToSection">>, <<"name">> := Name,
                     <<"itemListElement">> := Els} <- Items, is_binary(Name)],
    {joined(steps(Items)), [S || S = #{<<"steps">> := [_ | _]} <- Sections]}.

%% Some sites cut their sentences into steps ("Coupez les tomates en
%% quartiers," / "les aubergines en rondelles."): an untitled step starting in
%% lowercase continues the untitled one before.
joined(Steps) ->
    lists:reverse(lists:foldl(
                    fun(S = #{<<"text">> := T}, [#{<<"text">> := P} = Prev | Acc])
                          when not is_map_key(<<"title">>, S), not is_map_key(<<"title">>, Prev) ->
                            case continues(T) of
                                true -> [Prev#{<<"text">> := <<P/binary, " ", T/binary>>} | Acc];
                                false -> [S, Prev | Acc]
                            end;
                       (S, Acc) -> [S | Acc]
                    end, [], Steps)).

continues(T) -> re:run(T, "^\\p{Ll}", [unicode, ucp]) =/= nomatch.

%% Steps: one text (one step per line), HowToStep objects (one step each,
%% titled by their name when it is not the text itself), or sections (their
%% itemListElement), in any nesting.
steps(B) when is_binary(B) ->
    [#{<<"text">> => S} || Line <- re:split(B, "\\r?\\n|<br\\s*/?>", [caseless, {return, binary}]),
                           S <- [clean(Line)], S =/= <<>>];
steps(L) when is_list(L) -> lists:flatmap(fun steps/1, L);
steps(#{<<"itemListElement">> := Items}) -> steps(Items);
steps(M = #{<<"text">> := T}) when is_binary(T) ->
    case clean(T) of
        <<>> -> [];
        Text ->
            Name = clean(text(maps:get(<<"name">>, M, <<>>))),
            case Name =:= <<>> orelse Name =:= Text
                 orelse binary:longest_common_prefix([Name, Text]) =:= byte_size(Name) of
                true -> [headed(Text)];
                false -> [#{<<"title">> => Name, <<"text">> => Text}]
            end
    end;
steps(#{<<"name">> := T}) when is_binary(T) ->
    case clean(T) of
        <<>> -> [];
        S -> [#{<<"text">> => S}]
    end;
steps(_) -> [].

%% A long untitled step is titled by its first sentence when that one is
%% short, so the action reads first.
headed(Text) ->
    case string:length(Text) > ?LONG_STEP of
        false -> #{<<"text">> => Text};
        true ->
            case re:split(Text, "(?<=[.!?])\\s+", [unicode, {return, binary}, {parts, 2}]) of
                [First, Rest] when Rest =/= <<>> ->
                    case string:length(First) =< ?STEP_TITLE of
                        true -> #{<<"title">> => First, <<"text">> => Rest};
                        false -> #{<<"text">> => Text}
                    end;
                _ -> #{<<"text">> => Text}
            end
    end.

%% The longest of several yields ("8" and "8 gaufres" -> "8 gaufres").
yield(null) -> undefined;
yield(N) when is_integer(N) -> integer_to_binary(N);
yield(B) when is_binary(B) ->
    case clean(B) of
        <<>> -> undefined;
        C -> C
    end;
yield(L) when is_list(L) ->
    case lists:sort(fun(A, B) -> byte_size(A) >= byte_size(B) end,
                    [Y || X <- L, Y <- [yield(X)], Y =/= undefined]) of
        [Y | _] -> Y;
        [] -> undefined
    end;
yield(_) -> undefined.

%% @doc ISO 8601 duration ("PT1H30M") in French ("1 h 30 min"); undefined
%% when unreadable or zero.
-spec duration(binary()) -> binary() | undefined.
duration(D) ->
    case re:run(D, "^P(?:(\\d+)D)?(?:T(?:(\\d+)H)?(?:(\\d+)M)?(?:\\d+(?:\\.\\d+)?S)?)?$",
                [{capture, all_but_first, binary}]) of
        {match, Groups} ->
            Parts = [<<(integer_to_binary(binary_to_integer(V)))/binary, " ", Unit/binary>>
                     || {V, Unit} <- lists:zip(pad(Groups), [<<"j">>, <<"h">>, <<"min">>]),
                        V =/= <<>>, binary_to_integer(V) > 0],
            case Parts of
                [] -> undefined;
                _ -> iolist_to_binary(lists:join(<<" ">>, Parts))
            end;
        nomatch -> undefined
    end.

pad(G) -> G ++ lists:duplicate(3 - length(G), <<>>).

as_list(L) when is_list(L) -> L;
as_list(null) -> [];
as_list(X) -> [X].

text(B) when is_binary(B) -> B;
text(_) -> <<>>.

host(Url) ->
    case uri_string:parse(Url) of
        #{host := H} -> H;
        _ -> Url
    end.

%% @doc Tags out, entities decoded, whitespace collapsed.
-spec clean(binary()) -> binary().
clean(B) ->
    NoTags = re:replace(B, "<[^>]*>", " ", [global, unicode, {return, binary}]),
    Decoded = entities(NoTags),
    string:trim(re:replace(Decoded, "\\s+", " ", [global, unicode, {return, binary}])).

%% Named (common French ones), decimal and hex entities, in one scan.
entities(B) ->
    case re:run(B, "&(#[xX][0-9a-fA-F]{1,6}|#[0-9]{1,7}|[a-zA-Z]{2,8});",
                [global, {capture, all, index}]) of
        nomatch -> B;
        {match, Ms} ->
            {Parts, Last} =
                lists:foldl(fun([{S, L}, {NS, NL}], {Acc, Pos}) ->
                                Rep = entity(binary:part(B, NS, NL), binary:part(B, S, L)),
                                {[Rep, binary:part(B, Pos, S - Pos) | Acc], S + L}
                            end, {[], 0}, Ms),
            iolist_to_binary(lists:reverse([binary:part(B, Last, byte_size(B) - Last) | Parts]))
    end.

entity(<<"#", X, Hex/binary>>, Raw) when X =:= $x; X =:= $X -> cp(binary_to_integer(Hex, 16), Raw);
entity(<<"#", Dec/binary>>, Raw) -> cp(binary_to_integer(Dec), Raw);
entity(Name, Raw) ->
    case lists:keyfind(Name, 1, named()) of
        {_, CP} -> <<CP/utf8>>;
        false -> Raw
    end.

cp(CP, _Raw) when CP > 0, CP =< 16#10FFFF, not (CP >= 16#D800 andalso CP =< 16#DFFF) -> <<CP/utf8>>;
cp(_, Raw) -> Raw.

named() ->
    [{<<"amp">>, $&}, {<<"lt">>, $<}, {<<"gt">>, $>}, {<<"quot">>, $"}, {<<"apos">>, $'},
     {<<"nbsp">>, $\s}, {<<"deg">>, 16#B0}, {<<"frac12">>, 16#BD}, {<<"frac14">>, 16#BC},
     {<<"frac34">>, 16#BE}, {<<"laquo">>, 16#AB}, {<<"raquo">>, 16#BB},
     {<<"rsquo">>, 16#2019}, {<<"lsquo">>, 16#2018}, {<<"ldquo">>, 16#201C},
     {<<"rdquo">>, 16#201D}, {<<"hellip">>, 16#2026}, {<<"ndash">>, 16#2013},
     {<<"mdash">>, 16#2014}, {<<"oelig">>, 16#153}, {<<"OElig">>, 16#152},
     {<<"aelig">>, 16#E6}, {<<"ccedil">>, 16#E7}, {<<"Ccedil">>, 16#C7}]
        ++ [{<<L, Acc/binary>>, CP} || {L, Accs} <- accented(), {Acc, CP} <- Accs].

%% Grave, acute, circumflex and diaeresis letters (both cases).
accented() ->
    [{$a, [{<<"grave">>, 16#E0}, {<<"acute">>, 16#E1}, {<<"circ">>, 16#E2}, {<<"uml">>, 16#E4}]},
     {$e, [{<<"grave">>, 16#E8}, {<<"acute">>, 16#E9}, {<<"circ">>, 16#EA}, {<<"uml">>, 16#EB}]},
     {$i, [{<<"grave">>, 16#EC}, {<<"acute">>, 16#ED}, {<<"circ">>, 16#EE}, {<<"uml">>, 16#EF}]},
     {$o, [{<<"grave">>, 16#F2}, {<<"acute">>, 16#F3}, {<<"circ">>, 16#F4}, {<<"uml">>, 16#F6}]},
     {$u, [{<<"grave">>, 16#F9}, {<<"acute">>, 16#FA}, {<<"circ">>, 16#FB}, {<<"uml">>, 16#FC}]},
     {$A, [{<<"grave">>, 16#C0}, {<<"acute">>, 16#C1}, {<<"circ">>, 16#C2}]},
     {$E, [{<<"grave">>, 16#C8}, {<<"acute">>, 16#C9}, {<<"circ">>, 16#CA}]}].

%%--------------------------------------------------------------------
%% Helpers
%%--------------------------------------------------------------------

%% Lowercase, accents stripped, ligatures split.
norm(B) ->
    L = string:lowercase(B),
    L1 = binary:replace(binary:replace(L, <<"œ"/utf8>>, <<"oe">>, [global]),
                        <<"æ"/utf8>>, <<"ae">>, [global]),
    Nfd = unicode:characters_to_nfd_binary(L1),
    re:replace(Nfd, "\\p{Mn}+", "", [global, unicode, {return, binary}]).

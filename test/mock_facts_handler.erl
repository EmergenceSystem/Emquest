-module(mock_facts_handler).
-behaviour(cowboy_handler).
-export([init/2]).

%% Wikipedia + Wikidata API mock for the spec-sheet card. Every request bumps
%% env `emquest:mock_facts_hits'. The article is "Tour Eiffel" (infobox of
%% 4 rows, Wikidata item Q243: height 330 m, architect, year).
init(Req0, State) ->
    N = application:get_env(emquest, mock_facts_hits, 0),
    application:set_env(emquest, mock_facts_hits, N + 1),
    Qs = maps:from_list(cowboy_req:parse_qs(Req0)),
    Body = case Qs of
        #{<<"list">> := <<"search">>} ->
            #{<<"query">> => #{<<"search">> => [#{<<"title">> => <<"Tour Eiffel">>}]}};
        #{<<"action">> := <<"parse">>} ->
            #{<<"parse">> => #{<<"title">> => <<"Tour Eiffel">>, <<"text">> => infobox(),
                               <<"properties">> => #{<<"wikibase_item">> => <<"Q243">>}}};
        #{<<"props">> := <<"claims">>} ->
            #{<<"entities">> => #{<<"Q243">> => #{<<"claims">> => claims()}}};
        #{<<"props">> := <<"labels">>} ->
            #{<<"entities">> => labels()};
        _ -> #{}
    end,
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json; charset=utf-8">>},
                           iolist_to_binary(json:encode(Body)), Req0),
    {ok, Req, State}.

infobox() ->
    <<"<table class=\"infobox_v3 infobox\"><tbody>"
      "<tr><th scope=\"row\">Type</th><td>Tour de fer</td></tr>"
      "<tr><th scope=\"row\">Hauteur</th><td>330 m</td></tr>"
      "<tr><th colspan=\"2\">Histoire</th></tr>"
      "<tr><th scope=\"row\">Ouverture</th><td>1889<sup class=\"reference\">[1]</sup></td></tr>"
      "</tbody></table>">>.

claims() ->
    #{<<"P2048">> => [#{<<"mainsnak">> => #{<<"datatype">> => <<"quantity">>,
                         <<"datavalue">> => #{<<"value">> => #{<<"amount">> => <<"+330">>,
                             <<"unit">> => <<"http://www.wikidata.org/entity/Q11573">>}}}}],
      <<"P84">> => [#{<<"mainsnak">> => #{<<"datatype">> => <<"wikibase-item">>,
                       <<"datavalue">> => #{<<"value">> => #{<<"id">> => <<"Q1">>}}}}]}.

labels() ->
    L = fun(V) -> #{<<"labels">> => #{<<"fr">> => #{<<"value">> => V}}} end,
    #{<<"P2048">> => L(<<"hauteur">>), <<"P84">> => L(<<"architecte">>),
      <<"Q11573">> => L(<<"mètre"/utf8>>), <<"Q1">> => L(<<"Gustave Eiffel">>)}.

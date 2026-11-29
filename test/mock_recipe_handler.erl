-module(mock_recipe_handler).
-behaviour(cowboy_handler).
-export([init/2]).

%% Marmiton/750g-like mock. Every request bumps env `emquest:mock_recipe_hits'.
%% With env `emquest:mock_recipe_slow' = true it sleeps 6 s before answering.
%% Marmiton lists "Tarte au citron" before "Tarte aux fraises"; the wikiHow
%% search lists "formater un PC" before "assembler un ordinateur".
init(Req0, State) ->
    N = application:get_env(emquest, mock_recipe_hits, 0),
    application:set_env(emquest, mock_recipe_hits, N + 1),
    case application:get_env(emquest, mock_recipe_slow, false) of
        true -> timer:sleep(6000);
        _ -> ok
    end,
    Body = page(cowboy_req:path(Req0)),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"text/html; charset=utf-8">>},
                           Body, Req0),
    {ok, Req, State}.

page(<<"/recettes/recherche.aspx">>) ->
    <<"<html><body>"
      "<a href=\"/recettes/recette_tarte-au-citron_1.aspx\">Tarte au citron</a>"
      "<a href=\"/recettes/recette_tarte-aux-fraises_2.aspx\">Tarte aux fraises</a>"
      "</body></html>">>;
page(<<"/recherche/">>) ->
    <<"<html><body><a href=\"/tarte-aux-fraises-r9.htm\">x</a></body></html>">>;
page(<<"/recettes/recette_tarte-au-citron_1.aspx">>) -> recipe(<<"Tarte au citron">>);
page(<<"/recettes/recette_tarte-aux-fraises_2.aspx">>) -> recipe(<<"Tarte aux fraises">>);
page(<<"/tarte-aux-fraises-r9.htm">>) -> recipe(<<"Tarte aux fraises 750g">>);
page(<<"/wikiHowTo">>) ->
    <<"<html><body>"
      "<a href=\"http://localhost:19632/formater-un-PC\">Formater</a>"
      "<a href=\"http://localhost:19632/assembler-un-ordinateur\">Assembler</a>"
      "</body></html>">>;
page(<<"/formater-un-PC">>) -> howto(<<"Comment formater un PC">>);
page(<<"/assembler-un-ordinateur">>) -> howto(<<"Comment assembler un ordinateur (avec images) - wikiHow">>);
page(_) -> <<"<html></html>">>.

recipe(Name) ->
    Json = iolist_to_binary(json:encode(#{
        <<"@context">> => <<"https://schema.org">>,
        <<"@type">> => <<"Recipe">>,
        <<"name">> => Name,
        <<"recipeIngredient">> => [<<"250 g de fraises">>, <<"1 pate sablee">>],
        <<"recipeInstructions">> => [#{<<"@type">> => <<"HowToStep">>,
                                       <<"text">> => <<"Garnir la pate de fraises.">>}],
        <<"totalTime">> => <<"PT1H20M">>})),
    <<"<html><head><script type=\"application/ld+json\">", Json/binary,
      "</script></head><body></body></html>">>.

howto(Name) ->
    Json = iolist_to_binary(json:encode(#{
        <<"@context">> => <<"https://schema.org">>,
        <<"@type">> => <<"HowTo">>,
        <<"name">> => Name,
        <<"totalTime">> => <<"PT2H">>,
        <<"tool">> => [#{<<"@type">> => <<"HowToTool">>, <<"name">> => <<"Tournevis">>}],
        <<"step">> => [#{<<"@type">> => <<"HowToStep">>, <<"text">> => <<"Ouvrir le boitier.">>},
                       #{<<"@type">> => <<"HowToStep">>, <<"text">> => <<"Poser la carte mere.">>}]})),
    <<"<html><head><script type=\"application/ld+json\">", Json/binary,
      "</script></head><body></body></html>">>.

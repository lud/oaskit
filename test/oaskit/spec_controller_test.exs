defmodule Oaskit.SpecControllerTest do
  alias Oaskit.SpecController
  use Oaskit.ConnCase, async: true

  defp assert_json_content_type(conn) do
    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
  end

  defp assert_pretty(json_body) do
    assert String.contains?(json_body, "\n  ")
  end

  defp assert_not_pretty(json_body) do
    refute String.contains?(json_body, "\n")
  end

  defp decode_spec(conn) do
    Jason.decode!(conn.resp_body)
  end

  defp assert_is_spec(spec) do
    assert %{
             "openapi" => "3.1.1",
             "info" => %{"title" => _, "version" => _},
             "paths" => _
           } = spec
  end

  describe "PathsApiSpec integration" do
    test "serves JSON spec without pretty formatting by default", %{conn: conn} do
      conn = get(conn, ~p"/generated/openapi.json")

      assert_json_content_type(conn)
      assert_not_pretty(conn.resp_body)
      assert_is_spec(decode_spec(conn))
    end

    test "serves pretty-formatted JSON when pretty=true", %{conn: conn} do
      conn = get(conn, ~p"/generated/openapi.json?pretty=true")

      assert_json_content_type(conn)
      assert_pretty(conn.resp_body)

      assert %{"openapi" => "3.1.1"} = decode_spec(conn)
    end

    test "serves pretty-formatted JSON when pretty=1", %{conn: conn} do
      conn = get(conn, ~p"/generated/openapi.json?pretty=1")

      assert conn.status == 200
      assert_pretty(conn.resp_body)
    end

    test "serves compact JSON when pretty=false", %{conn: conn} do
      conn = get(conn, ~p"/generated/openapi.json?pretty=false")

      assert conn.status == 200
      assert_not_pretty(conn.resp_body)
    end

    test "serves compact JSON when pretty parameter is not provided", %{conn: conn} do
      conn = get(conn, ~p"/generated/openapi.json")

      assert conn.status == 200
      assert_not_pretty(conn.resp_body)
    end

    test "contains paths from PathsApiSpec filter", %{conn: conn} do
      # PathsApiSpec filters for "/generated" routes only
      conn = get(conn, ~p"/generated/openapi.json")

      path_keys = Map.keys(decode_spec(conn)["paths"])

      assert Enum.any?(path_keys, &String.starts_with?(&1, "/generated"))
      assert not Enum.any?(path_keys, &String.starts_with?(&1, "/provided"))
    end

    test "includes server configuration from PathsApiSpec", %{conn: conn} do
      conn = get(conn, ~p"/generated/openapi.json")

      assert %{"servers" => servers} = decode_spec(conn)
      assert is_list(servers)
      refute Enum.empty?(servers)

      server_urls = Enum.map(servers, & &1["url"])
      assert Enum.any?(server_urls, &String.contains?(&1, "localhost"))
    end

    test "removes JSV internal metadata from spec", %{conn: conn} do
      conn = get(conn, ~p"/generated/openapi.json")

      assert not String.contains?(conn.resp_body, "jsv-cast")
      assert not String.contains?(conn.resp_body, "x-jsv-cast")
    end

    test "sets CORS header for cross-origin access", %{conn: conn} do
      # The header is present because it is declared in the router
      conn = get(conn, ~p"/generated/openapi.json")

      assert conn.status == 200
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    end

    test "serves Redoc pinned to an exact version with subresource integrity", %{conn: conn} do
      conn = get(conn, ~p"/generated/redoc")

      assert conn.status == 200
      body = conn.resp_body

      # The Redoc bundle must be pinned to a specific version (never "latest")
      # and guarded with an SRI hash + crossorigin so a swapped CDN bundle
      # cannot execute.
      assert body =~
               ~r{src="https://cdn\.redoc\.ly/redoc/v\d+\.\d+\.\d+/bundles/redoc\.standalone\.js"}

      refute body =~ "redoc/latest/"
      assert body =~ ~r{integrity="sha384-[A-Za-z0-9+/=]+"}
      assert body =~ ~s{crossorigin="anonymous"}
    end

    test "serves Redoc 3 as a module pinned with subresource integrity", %{conn: conn} do
      conn = get(conn, ~p"/generated/redoc3")

      assert conn.status == 200
      body = conn.resp_body

      [_, src] =
        Regex.run(
          ~r{import \{init\} from "(https://cdn\.redoc\.ly/redoc/v3\.\d+\.\d+/bundles/redoc\.standalone\.js)"},
          body
        )

      [_, sri] =
        Regex.run(~r{"integrity":\{"#{Regex.escape(src)}":"(sha384-[A-Za-z0-9+/=]+)"\}}, body)

      assert body =~
               ~s{<link rel="modulepreload" href="#{src}" integrity="#{sri}" crossorigin="anonymous">}

      assert body =~ ~s{init("/generated/openapi.json",}
      refute body =~ "Redoc.init"
    end

    test "serves Swagger UI pinned with subresource integrity", %{conn: conn} do
      conn = get(conn, ~p"/generated/swagger")

      assert conn.status == 200
      body = conn.resp_body

      assert body =~
               ~r{src="https://cdn\.jsdelivr\.net/npm/swagger-ui-dist@\d+\.\d+\.\d+/swagger-ui-bundle\.js" integrity="sha384-[A-Za-z0-9+/=]+" crossorigin="anonymous"}

      assert body =~
               ~r{href="https://cdn\.jsdelivr\.net/npm/swagger-ui-dist@\d+\.\d+\.\d+/swagger-ui\.css" integrity="sha384-}

      assert body =~ ~s{url:"/generated/openapi.json"}
      assert body =~ ~s{"docExpansion":"none"}
    end

    test "Swagger UI passes the oauth map to initOAuth", %{conn: conn} do
      body = get(conn, ~p"/generated/swagger").resp_body
      assert body =~ ~s{window.ui.initOAuth(}
      assert body =~ ~s{"clientId":"test-client"}
      assert body =~ ~s{"usePkceWithAuthorizationCodeGrant":true}
    end

    test "Swagger UI does not call initOAuth without option", %{conn: conn} do
      body = SpecController.call(conn, SpecController.init(swagger_ui: "/x.json")).resp_body
      refute body =~ "initOAuth"
    end

    test "escapes script end tags in the oauth map", %{conn: conn} do
      opts =
        SpecController.init(swagger_ui: "/x.json", swagger_ui_oauth: %{"a" => "</script>"})

      body = SpecController.call(conn, opts).resp_body
      refute body =~ ~s{"a":"</script>}
      assert body =~ ~s{"a":"\\u003c/script>"}
    end

    test "serves the OAuth2 redirect page", %{conn: conn} do
      conn = get(conn, ~p"/generated/oauth2-redirect.html")
      assert conn.status == 200
      assert [ct] = get_resp_header(conn, "content-type")
      assert ct =~ "text/html"

      assert conn.resp_body =~
               ~r{src="https://cdn\.jsdelivr\.net/npm/swagger-ui-dist@\d+\.\d+\.\d+/oauth2-redirect\.js" integrity="sha384-[A-Za-z0-9+/=]+" crossorigin="anonymous"}
    end

    test "Swagger UI points to a URL that serves a valid OpenAPI spec", %{conn: conn} do
      body = get(conn, ~p"/generated/swagger").resp_body
      [_, spec_url] = Regex.run(~r/url:("[^"]*")/, body)
      spec_url = Jason.decode!(spec_url)

      spec_conn = get(build_conn(), spec_url)
      assert_json_content_type(spec_conn)
      assert_is_spec(decode_spec(spec_conn))
    end

    test "documentation UI routes are not listed in the spec paths", %{conn: conn} do
      paths = Map.keys(decode_spec(get(conn, ~p"/generated/openapi.json"))["paths"])

      refute "/generated/swagger" in paths
      refute "/generated/redoc" in paths
      refute "/generated/redoc3" in paths
      refute "/generated/oauth2-redirect.html" in paths
      refute "/generated/openapi.json" in paths
    end

    test "Swagger UI config cannot override url and dom_id", %{conn: conn} do
      opts =
        SpecController.init(
          swagger_ui: "/x.json",
          swagger_ui_config: %{"url" => "/evil.json", "dom_id" => "#evil"}
        )

      body = SpecController.call(conn, opts).resp_body
      assert body =~ ~s{url:"/x.json",dom_id:"#swagger-ui"}
    end

    test "Redoc 3 disables telemetry unless configured", %{conn: conn} do
      body = get(conn, ~p"/generated/redoc3").resp_body
      assert body =~ ~s{"disableTelemetry":true}
      assert body =~ ~s{"hideDownloadButtons":true}

      opts =
        SpecController.init(redoc3: "/x.json", redoc_config: %{disableTelemetry: false})

      body = SpecController.call(conn, opts).resp_body
      assert body =~ ~s{"disableTelemetry":false}
      refute body =~ ~s{"disableTelemetry":true}
    end

    for {option, config} <- [
          redoc: :redoc_config,
          redoc3: :redoc_config,
          swagger_ui: :swagger_ui_config
        ] do
      test "#{option} escapes script end tags in path and config", %{conn: conn} do
        opts =
          SpecController.init([
            {unquote(option), "/</script><script>alert(1)//"},
            {unquote(config), %{"x" => "</script><script>alert(2)//"}}
          ])

        body = SpecController.call(conn, opts).resp_body

        refute body =~ "<script>alert"
        assert body =~ ~S{"/\u003c/script>\u003cscript>alert(1)//"}
        assert body =~ ~S{"x":"\u003c/script>\u003cscript>alert(2)//"}
      end
    end
  end

  describe "DeclarativeApiSpec integration" do
    test "serves DeclarativeApiSpec JSON", %{conn: conn} do
      conn = get(conn, ~p"/provided-openapi.json")

      assert_json_content_type(conn)
      assert_is_spec(decode_spec(conn))
    end

    test "serves pretty-formatted DeclarativeApiSpec when requested", %{conn: conn} do
      conn = get(conn, ~p"/provided-openapi.json?pretty=true")

      assert_json_content_type(conn)
      assert_pretty(conn.resp_body)

      assert_is_spec(decode_spec(conn))
    end
  end
end

#!/usr/bin/env elixir
Mix.install([:req])

defmodule UpdateSwaggerUi do
  @moduledoc """
  Pins the swagger-ui-dist assets used by `Oaskit.SpecController` to the latest
  published release of the pinned major version and refreshes their Subresource
  Integrity (SRI) hashes.

  Each CDN file is checked to be byte-identical to the file in the npm tarball
  (itself checked against the registry integrity hash), then its `sha384` SRI
  hash is written to the matching `@swagger_ui_*` module attributes in the
  source file. It then compiles the project and runs the test suite. It fails
  before changing anything when npm publishes a major version that has no pin.

      ./tools/update-swagger-ui.exs

  The weekly CI workflow runs the same script and then fails if it produced any
  change.
  """

  @root Path.expand("..", __DIR__)
  @source Path.join(@root, "lib/oaskit/spec_controller.ex")

  @swagger_cdn "https://cdn.jsdelivr.net/npm/swagger-ui-dist@~s/"

  # Each pin: npm package, pinned major version, version attribute in the source
  # file, and the files to check as {CDN URL template, path in the npm tarball,
  # SRI attribute}.
  @pins [
    %{
      package: "swagger-ui-dist",
      major: 5,
      version_attr: "swagger_ui_version",
      files: [
        {@swagger_cdn <> "swagger-ui-bundle.js", "package/swagger-ui-bundle.js", "swagger_ui_js_sri"},
        {@swagger_cdn <> "swagger-ui.css", "package/swagger-ui.css", "swagger_ui_css_sri"},
        {@swagger_cdn <> "oauth2-redirect.js", "package/oauth2-redirect.js", "swagger_ui_oauth2_sri"}
      ]
    }
  ]

  def run do
    releases_by_package =
      @pins |> Enum.map(& &1.package) |> Enum.uniq() |> Map.new(&{&1, fetch_stable_releases(&1)})

    Enum.each(@pins, fn pin ->
      check_unpinned_major!(pin.package, Map.fetch!(releases_by_package, pin.package))
    end)

    Enum.each(@pins, fn pin ->
      releases = Map.fetch!(releases_by_package, pin.package)
      {version, dist} = latest_of_major!(pin.package, releases, pin.major)
      version = Version.to_string(version)
      log("latest #{pin.package} #{pin.major}.x version: #{version}")

      tarball = fetch_tarball!(dist)
      update_source!(pin.version_attr, version)

      Enum.each(pin.files, fn {cdn_template, tar_path, sri_attr} ->
        url = :io_lib.format(cdn_template, [version]) |> IO.iodata_to_binary()
        body = fetch_file(url)
        verify_against_npm!(body, tarball, tar_path, url)
        sri = sri_hash(body)

        log("file: #{url} (#{byte_size(body)} bytes, matches npm tarball)")
        log("sri: #{sri}")

        update_source!(sri_attr, sri)
      end)
    end)

    log("updated #{Path.relative_to(@source, @root)}")

    mix!(["compile", "--force", "--warnings-as-errors"])
    mix!(["test"])

    log("done")
  end

  defp fetch_stable_releases(package) do
    case Req.get!("https://registry.npmjs.org/#{package}") do
      %{status: 200, body: %{"versions" => versions}} when is_map(versions) ->
        Enum.flat_map(versions, fn {vsn, meta} ->
          case Version.parse(vsn) do
            {:ok, %Version{pre: [], build: nil} = version} -> [{version, meta["dist"]}]
            _ -> []
          end
        end)

      other ->
        fail("unexpected response from npm registry for #{package}: #{inspect(other.status)}")
    end
  end

  defp latest_of_major!(package, releases, major) do
    case Enum.filter(releases, fn {version, _} -> version.major == major end) do
      [] -> fail("npm has no stable #{package} #{major}.x version")
      list -> Enum.max_by(list, &elem(&1, 0), Version)
    end
  end

  defp check_unpinned_major!(package, releases) do
    {latest, _} = Enum.max_by(releases, &elem(&1, 0), Version)
    max_pinned = for(%{package: ^package, major: m} <- @pins, do: m) |> Enum.max()

    if latest.major > max_pinned do
      fail("#{package} #{latest.major}.x is published but has no pin in #{@source}")
    end
  end

  defp fetch_file(url) do
    # `decode_body: false` keeps the raw bytes so the SRI hash matches exactly
    # what the browser will download.
    case Req.get!(url, decode_body: false) do
      %{status: 200, body: body} when byte_size(body) > 0 ->
        body

      other ->
        fail("could not download #{url} (status #{other.status})")
    end
  end

  # The tarball must match the integrity hash published by the registry.
  defp fetch_tarball!(%{"tarball" => tarball_url, "integrity" => integrity}) do
    tarball =
      case Req.get!(tarball_url, decode_body: false, raw: true) do
        %{status: 200, body: body} -> body
        other -> fail("could not download #{tarball_url} (status #{other.status})")
      end

    if integrity != "sha512-" <> Base.encode64(:crypto.hash(:sha512, tarball)) do
      fail("#{tarball_url} does not match the npm integrity #{integrity}")
    end

    {tarball_url, tarball}
  end

  defp fetch_tarball!(dist) do
    fail("npm dist metadata lacks tarball or integrity: #{inspect(dist)}")
  end

  # The CDN file must be byte-identical to the one in the npm tarball.
  defp verify_against_npm!(body, {tarball_url, tarball}, tar_path, url) do
    file = String.to_charlist(tar_path)

    npm_body =
      case :erl_tar.extract({:binary, tarball}, [:compressed, :memory, files: [file]]) do
        {:ok, [{^file, content}]} -> content
        other -> fail("could not extract #{tar_path} from #{tarball_url}: #{inspect(other)}")
      end

    if body != npm_body do
      fail("CDN file #{url} differs from #{tar_path} in #{tarball_url}")
    end
  end

  defp sri_hash(bundle) do
    "sha384-" <> Base.encode64(:crypto.hash(:sha384, bundle))
  end

  defp update_source!(attr, value) do
    @source |> File.read!() |> replace_attr!(attr, value) |> then(&File.write!(@source, &1))
  end

  defp replace_attr!(source, attr, value) do
    pattern = ~r/@#{attr} "[^"]*"/

    unless Regex.match?(pattern, source) do
      fail("could not find `@#{attr}` attribute in #{@source}")
    end

    # Replace with a function so the value (which contains SRI base64 chars like
    # `+` and `/`) is inserted verbatim, without replacement-string escaping.
    Regex.replace(pattern, source, fn _ -> ~s(@#{attr} "#{value}") end, global: false)
  end

  defp mix!(args) do
    log("mix #{Enum.join(args, " ")}")

    {_, status} =
      System.cmd("mix", args,
        cd: @root,
        into: IO.stream(:stdio, :line),
        stderr_to_stdout: true
      )

    if status != 0 do
      fail("`mix #{Enum.join(args, " ")}` exited with status #{status}")
    end
  end

  defp log(message) do
    IO.puts([IO.ANSI.cyan(), "[update-swagger-ui] ", IO.ANSI.reset(), message])
  end

  defp fail(message) do
    IO.puts(:stderr, [IO.ANSI.red(), "[update-swagger-ui] ", message, IO.ANSI.reset()])
    System.halt(1)
  end
end

UpdateSwaggerUi.run()

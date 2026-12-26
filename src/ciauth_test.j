# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.31.0
#
# White-box tests for ciauth.j: authorising a write with nobody at a browser.
# Run with:
#
#     jennifer test src/ciauth_test.j
#
# The overlay is spliced over ciauth.j, so its own names are bare and its
# imports come through their aliases (registry.percentEncode).
#
# The environment is the input under test here, so each test sets what it needs
# and clears it again: a leaked variable would otherwise decide a later test.

use testing;

# clearEnv puts every variable this module reads back to unset.
func clearEnv() {
    os.setEnv(GH_URL_VAR, "");
    os.setEnv(GH_TOKEN_VAR, "");
    os.setEnv(ENV_TOKEN, "");
    os.setEnv(ENV_TRUSTED_AUDIENCE, "");
    for (def name in CI_VARS) {
        os.setEnv($name, "");
    }
}

# inGithubJob sets the two variables a GitHub Actions job with
# `id-token: write` is given.
func inGithubJob() {
    os.setEnv(GH_URL_VAR, "https://token.actions.example/?api-version=2.0");
    os.setEnv(GH_TOKEN_VAR, "request-token");
}

# --- the mint request --------------------------------------------------------

func testTheAudienceIsAppendedToAnExistingQuery() {
    testing.assertEqual(
        mintUrl("https://t.example/?api-version=2.0", "reg.example"),
        "https://t.example/?api-version=2.0&audience=reg.example");
}

func testTheAudienceStartsAQueryWhenThereIsNone() {
    testing.assertEqual(
        mintUrl("https://t.example/token", "reg.example"),
        "https://t.example/token?audience=reg.example");
}

func testAnAudienceThatIsAUrlIsEncoded() {
    def url as string init mintUrl("https://t.example/?v=1", "https://registry.example");
    testing.assertContains($url, "audience=https%3A%2F%2Fregistry.example");
}

func testTheMintReplyCarriesTheToken() {
    testing.assertEqual(parseMintReply('{"value":"eyJhbGc.body.sig"}'), "eyJhbGc.body.sig");
}

func testAMintReplyWithoutAValueYieldsNothing() {
    testing.assertEqual(parseMintReply('{"error":"no id-token permission"}'), "");
}

func testAMintReplyThatIsNotJsonYieldsNothing() {
    testing.assertEqual(parseMintReply("<html>502</html>"), "");
}

# --- which mechanisms are available -----------------------------------------

func testAnIdentityProviderNeedsBothVariables() {
    clearEnv();
    os.setEnv(GH_URL_VAR, "https://t.example/");
    testing.assertEqual(identityProvider(), "");
    inGithubJob();
    testing.assertEqual(identityProvider(), "github-actions");
    clearEnv();
}

func testNoIdentityProviderOutsideAJob() {
    clearEnv();
    testing.assertEqual(identityProvider(), "");
}

# --- which providers the registry accepts -----------------------------------

func testAnEmptyProviderListAcceptsAnyProvider() {
    def none as list of string init [];
    testing.assertTrue(providerAccepted($none, "github-actions"));
}

func testTheReferenceSpellingIsAccepted() {
    testing.assertTrue(providerAccepted(["github-actions", "gitlab-ci"], "github-actions"));
}

# The same issuer is spelled with and without its CI suffix.
func testSpellingDifferencesAreTolerated() {
    testing.assertTrue(providerAccepted(["github"], "github-actions"));
    testing.assertTrue(providerAccepted(["GitHub-Actions"], "github-actions"));
    testing.assertTrue(providerAccepted(["gitlab"], "gitlab-ci"));
    testing.assertTrue(providerAccepted(["gitlab-ci"], "gitlab"));
    testing.assertTrue(providerAccepted([" github_actions "], "github-actions"));
}

func testAnotherProviderIsNotAccepted() {
    testing.assertFalse(providerAccepted(["gitlab-ci", "gitea-actions"], "github-actions"));
    # Not a prefix match: a family is compared whole.
    testing.assertFalse(providerAccepted(["git"], "github-actions"));
    testing.assertFalse(providerAccepted(["github-actions"], ""));
}

# A job with no identity is not a failure: it means "try the next mechanism".
func testATrustedGrantOutsideAJobFindsNothingAndFailsNothing() {
    clearEnv();
    def g as Grant init trustedGrant("https://reg.example", "https://reg.example");
    testing.assertFalse($g.found);
    testing.assertEqual($g.error, "");
}

# The audience is the only thing stopping a token being replayed at another
# registry, so a client that cannot read one must not invent one.
func testATrustedGrantRefusesToChooseAnAudience() {
    clearEnv();
    inGithubJob();
    def g as Grant init trustedGrant("https://reg.example", "");
    testing.assertFalse($g.found);
    testing.assertContains($g.error, "must not choose one of its own");
    clearEnv();
}

# --- the audience a token may be minted for ---------------------------------

func testAnOriginIsNormalised() {
    testing.assertEqual(origin("https://Registry.Example"), "https://registry.example");
    testing.assertEqual(origin("HTTPS://registry.example/"), "https://registry.example");
    testing.assertEqual(origin("https://registry.example:443"), "https://registry.example");
    testing.assertEqual(origin("http://registry.example:80/"), "http://registry.example");
    testing.assertEqual(origin("https://registry.example/v1/x"), "https://registry.example");
    testing.assertEqual(
        origin("https://registry.example:8443/a/"),
        "https://registry.example:8443");
    testing.assertEqual(origin("http://registry.example:443"), "http://registry.example:443");
    testing.assertEqual(origin("https://registry.example:00443"), "https://registry.example");
    testing.assertEqual(origin("http://[::1]:8080/r"), "http://[::1]:8080");
    testing.assertEqual(origin("https://[::1]:443"), "https://[::1]");
}

func testAnOriginOfSomethingElseIsEmpty() {
    for (def url in [
        "",
        "registry.example",
        "ftp://registry.example",
        "https://user@registry.example",
        "https://registry.example?x=1",
        "https://registry.example:http",
        "https://registry.example:0",
        "https://registry.example:65536",
        "https://[::1",
        "https://[::1]x"
    ]) {
        testing.assertEqual($url + " -> " + origin($url), $url + " -> ");
    }
}

func testTheConfiguredRegistrysOriginIsAccepted() {
    clearEnv();
    testing.assertEqual(
        audienceProblem("https://Registry.Example:443/", "https://registry.example"),
        "");
}

# The advertised audience is compared as given: the registry advertises the
# normalised origin, so another spelling of it is another audience.
func testAnyOtherAudienceIsRefused() {
    clearEnv();
    for (def audience in [
        "https://other.example",
        "https://registry.example/",
        "https://Registry.example",
        "registry.example",
        "http://registry.example",
        "https://registry.example:8443"
    ]) {
        def why as string init audienceProblem("https://registry.example", $audience);
        testing.assertContains($why, "\"" + $audience + "\"");
        testing.assertContains($why, "\"https://registry.example\"");
        testing.assertContains($why, ENV_TRUSTED_AUDIENCE + "=" + $audience);
    }
}

func testTheTrustedAudienceVariableAcceptsOnlyItsExactValue() {
    clearEnv();
    os.setEnv(ENV_TRUSTED_AUDIENCE, "https://public.example");
    testing.assertEqual(audienceProblem("https://mirror.example", "https://public.example"), "");
    testing.assertFalse(audienceProblem("https://mirror.example", "https://public.example/") == "");
    testing.assertFalse(audienceProblem("https://mirror.example", "https://other.example") == "");
    clearEnv();
}

# An unusable base has no origin, and nothing matches an empty one.
func testABaseWithNoOriginAcceptsNoAudience() {
    clearEnv();
    testing.assertFalse(audienceProblem("not a url", "") == "");
}

# The check comes before the mint: the token endpoint here is a loopback port
# nothing answers on, so a mint attempt would fail with "identity provider".
func testATrustedGrantForAForeignAudienceMintsNothing() {
    clearEnv();
    os.setEnv(GH_URL_VAR, "http://127.0.0.1:1/?api-version=2.0");
    os.setEnv(GH_TOKEN_VAR, "request-token");
    def g as Grant init trustedGrant("https://mirror.example", "https://public.example");
    testing.assertFalse($g.found);
    testing.assertContains($g.error, ENV_TRUSTED_AUDIENCE);
    testing.assertFalse(strings.contains($g.error, "identity provider"));
    clearEnv();
}

func testTheEnvironmentTokenIsRead() {
    clearEnv();
    os.setEnv(ENV_TOKEN, "  ci-token  ");
    def g as Grant init environmentGrant();
    testing.assertTrue($g.found);
    testing.assertEqual($g.token, "ci-token");
    clearEnv();
}

func testNoEnvironmentTokenFindsNothing() {
    clearEnv();
    testing.assertFalse(environmentGrant().found);
}

# Neither non-interactive mechanism can be renewed by this client: one is
# somebody else's standing secret, the other has to come from the CI system.
func testNeitherCiMechanismClaimsToBeRefreshable() {
    clearEnv();
    os.setEnv(ENV_TOKEN, "ci-token");
    testing.assertFalse(environmentGrant().refreshable);
    clearEnv();
}

# --- is anybody there -------------------------------------------------------

func testACiVariableMeansNoBodyIsWatching() {
    clearEnv();
    os.setEnv("CI", "true");
    testing.assertTrue(inCi());
    testing.assertFalse(isInteractive());
    clearEnv();
}

func testAnEmptyCiVariableIsNotACiSystem() {
    clearEnv();
    os.setEnv("CI", "");
    testing.assertFalse(inCi());
}

func testEachKnownCiVariableCounts() {
    for (def name in CI_VARS) {
        clearEnv();
        os.setEnv($name, "1");
        testing.assertTrue(inCi());
    }
    clearEnv();
}

# --- reporting ---------------------------------------------------------------

func testNothingIsReportedForAnEmptyGrant() {
    testing.assertEqual(describe(noGrant()), "");
}

func testTheMechanismIsReported() {
    testing.assertContains(describe(heldGrant("secret", BY_TRUSTED, false)), BY_TRUSTED);
}

# The whole point of reporting the mechanism is that it is not the token.
func testTheReportNeverCarriesTheToken() {
    def g as Grant init heldGrant("super-secret-token", BY_ENVIRONMENT, false);
    testing.assertFalse(strings.indexOf(describe($g), "super-secret-token") >= 0);
}

func testAFailedGrantIsNotAFoundOne() {
    def g as Grant init failedGrant("the provider said no");
    testing.assertFalse($g.found);
    testing.assertEqual($g.token, "");
    testing.assertContains($g.error, "said no");
}

# A pinned token is matched the way [registries] matches a URL: host case and a
# trailing slash do not matter, path case does.
func testAPinnedTokenComparesRegistriesAsTheMappingDoes() {
    os.setEnv(ENV_TOKEN, "ci-token");
    os.setEnv(ENV_TOKEN_REGISTRY, "https://R.example/Reg/");
    testing.assertTrue(environmentGrantFor("https://r.example/Reg").found);
    testing.assertFalse(environmentGrantFor("https://r.example/reg").found);
    os.setEnv(ENV_TOKEN, "");
    os.setEnv(ENV_TOKEN_REGISTRY, "");
}

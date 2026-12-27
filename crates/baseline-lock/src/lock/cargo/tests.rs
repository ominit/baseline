use super::git_checkout;

#[test]
fn git_sources_are_fetched_at_the_resolved_commit() {
    for query in ["", "?rev=12ab", "?rev=release", "?branch=main", "?tag=v1"] {
        let source = format!("git+https://example.com/a{query}#12abcdef");
        let checkout = git_checkout(&source).expect("a git checkout");
        assert_eq!(checkout.url, "https://example.com/a");
        assert_eq!(checkout.commit, "12abcdef");
    }
}

#[test]
fn git_sources_require_a_resolved_commit() {
    assert!(git_checkout("git+https://example.com/a?rev=release").is_none());
    assert!(git_checkout("git+https://example.com/a?rev=release#").is_none());
    assert!(git_checkout("registry+https://example.com/a#12abcdef").is_none());
}

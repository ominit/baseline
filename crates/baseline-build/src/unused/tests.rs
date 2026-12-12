use serde_json::json;

use super::common_unused;

#[test]
fn warns_only_for_direct_dependencies_unused_by_every_target() {
    let lib = json!({"unused": {"cli": "cli lib", "pinned": "pinned lib", "old-name": "old lib"}});
    let bin =
        json!({"unused": {"data": "data lib", "pinned": "pinned lib", "old-name": "old lib"}});
    let transitive = ["pinned lib".to_owned()].into();
    assert_eq!(common_unused(&[lib, bin], &transitive), ["old-name"]);
}

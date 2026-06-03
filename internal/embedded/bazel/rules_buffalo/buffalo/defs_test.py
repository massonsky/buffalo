import unittest
from pathlib import Path


def _defs_content() -> str:
    return Path(__file__).with_name("defs.bzl").read_text(encoding="utf-8")


class BuffaloProtoGenDefsTest(unittest.TestCase):
    def test_manual_tags_are_forwarded_to_private_compile_target(self):
        content = _defs_content()

        self.assertIn('compile_tags = kwargs.get("tags", [])', content)
        self.assertIn("tags = compile_tags", content)
        self.assertIn('visibility = ["//visibility:private"]', content)

    def test_copy_mode_exposes_postprocess_and_tonic_014_compatibility(self):
        content = _defs_content()

        self.assertIn("postprocess_replacements = []", content)
        self.assertIn("tonic_version = None", content)
        self.assertIn("_TONIC_014_REPLACEMENTS = [", content)
        self.assertIn("tonic::body::BoxBody=tonic::body::Body", content)
        self.assertIn("tonic::codec::ProstCodec=tonic_prost::ProstCodec", content)
        self.assertIn("empty_body()=tonic::body::Body::empty()", content)
        self.assertIn('args.extend(["--postprocess-replacement", replacement])', content)


if __name__ == "__main__":
    unittest.main()

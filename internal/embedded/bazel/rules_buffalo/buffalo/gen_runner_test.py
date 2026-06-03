import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import gen_runner


class CopyGeneratedFilesTest(unittest.TestCase):
    def test_updates_read_only_existing_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src_dir = root / "src"
            dst_dir = root / "dst"
            src_dir.mkdir()
            dst_dir.mkdir()

            (src_dir / "service.rs").write_bytes(b"new generated output")
            dst_file = dst_dir / "service.rs"
            dst_file.write_bytes(b"old generated output")
            os.chmod(dst_file, stat.S_IRUSR | stat.S_IRGRP | stat.S_IROTH)

            copied, updated, skipped = gen_runner._copy_generated_files(str(src_dir), str(dst_dir))

            self.assertEqual((copied, updated, skipped), (0, 1, 0))
            self.assertEqual(dst_file.read_bytes(), b"new generated output")
            self.assertTrue(dst_file.stat().st_mode & stat.S_IWUSR)

    def test_new_file_does_not_inherit_read_only_source_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src_dir = root / "src"
            dst_dir = root / "dst"
            src_dir.mkdir()

            src_file = src_dir / "service.rs"
            src_file.write_bytes(b"generated output")
            os.chmod(src_file, stat.S_IRUSR | stat.S_IRGRP | stat.S_IROTH)

            try:
                copied, updated, skipped = gen_runner._copy_generated_files(str(src_dir), str(dst_dir))
            finally:
                gen_runner._make_user_writable(str(src_file))

            dst_file = dst_dir / "service.rs"
            self.assertEqual((copied, updated, skipped), (1, 0, 0))
            self.assertEqual(dst_file.read_bytes(), b"generated output")
            self.assertTrue(dst_file.stat().st_mode & stat.S_IWUSR)

    def test_postprocess_replacements_apply_before_compare(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src_dir = root / "src"
            dst_dir = root / "dst"
            src_dir.mkdir()

            (src_dir / "service.rs").write_bytes(
                b"tonic::body::BoxBody\n"
                b"tonic::codec::ProstCodec\n"
                b"empty_body()\n"
            )
            replacements = gen_runner._parse_replacements(
                [
                    "tonic::body::BoxBody=tonic::body::Body",
                    "tonic::codec::ProstCodec=tonic_prost::ProstCodec",
                    "empty_body()=tonic::body::Body::empty()",
                ]
            )

            copied, updated, skipped = gen_runner._copy_generated_files(
                str(src_dir),
                str(dst_dir),
                replacements,
            )

            dst_file = dst_dir / "service.rs"
            self.assertEqual((copied, updated, skipped), (1, 0, 0))
            self.assertEqual(
                dst_file.read_bytes(),
                b"tonic::body::Body\n"
                b"tonic_prost::ProstCodec\n"
                b"tonic::body::Body::empty()\n",
            )

            copied, updated, skipped = gen_runner._copy_generated_files(
                str(src_dir),
                str(dst_dir),
                replacements,
            )
            self.assertEqual((copied, updated, skipped), (0, 0, 1))

    def test_replacement_requires_non_empty_source(self):
        with self.assertRaises(ValueError):
            gen_runner._parse_replacements(["=replacement"])


if __name__ == "__main__":
    unittest.main()

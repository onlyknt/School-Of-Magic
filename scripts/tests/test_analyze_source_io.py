import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('analyze_source_io',
    Path(__file__).resolve().parents[1] / 'analyze_source_io.py')
analyzer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(analyzer)


def row(start=0, end=100, offset=0, actual=10, thread=1, result=0):
    return dict(start_ns=start, end_ns=end, thread=thread, source='image', device=1,
                inode=2, mount_generation=1, logical_offset=offset,
                physical_offset=offset, requested=10, bounded=10, actual=actual,
                result=result, backend='pread', wait_ns=0)


class AnalysisTests(unittest.TestCase):
    def test_overlap_not_sum(self):
        result = analyzer.analyze_source([row(), row(50, 150, thread=2)])
        self.assertEqual(result['sum_ms'], .0002)
        self.assertEqual(result['union_ms'], .00015)
        self.assertEqual(result['overlap_ms'], .00005)
        self.assertEqual(result['peak_concurrent'], 2)

    def test_touching_and_empty_intervals(self):
        result = analyzer.interval_stats([(0, 10), (10, 20), (15, 15)])
        self.assertEqual(result['peak_concurrent'], 1)
        self.assertEqual(result['overlap_ms'], 0)
        self.assertEqual(analyzer.interval_stats([])['union_ms'], 0)

    def test_failure_bytes_are_unknown_not_negative_total(self):
        result = analyzer.analyze_source([row(actual=-1, result=5)])
        self.assertEqual(result['actual_bytes'], 0)
        self.assertEqual(result['unknown_actual'], 1)

    def test_invalid_bounds_and_time(self):
        for bad in [row(end=-1), row(actual=11), dict(row(), bounded=11)]:
            with self.assertRaises(ValueError):
                analyzer.analyze_source([bad])

    def test_locality_scoped_to_thread_and_identity(self):
        result = analyzer.analyze_source([row(), row(150, 200, offset=10),
                                         row(250, 300, offset=20, thread=2)])
        self.assertEqual(result['locality']['adjacent'], 1)
        result = analyzer.analyze_source([row(), dict(row(150, 200, offset=10), inode=3)])
        self.assertEqual(result['locality']['same_thread_source_pairs'], 0)

    def test_explicit_origin_windows(self):
        result = analyzer.analyze_source([row(2_000_000_000, 2_000_000_100)],
                                         origin_ns=0, window_seconds=1)
        self.assertEqual(result['windows'][0]['start_s'], 2)
        self.assertEqual(result['window_clock'], 'explicit_origin')

    def test_nearest_rank_percentiles(self):
        self.assertEqual(analyzer.percentiles([4, 1, 3, 2]),
                         dict(p50=2, p95=4, p99=4, max=4))

    def test_truncated_frame_row_reported(self):
        result = analyzer.analyze_frames([dict(frame='1', name='@frame_ms', value='33'),
                                          dict(frame='2', name=None, value=None)])
        self.assertEqual(result['malformed_rows'], 1)
        self.assertEqual(result['frames'], 1)
        self.assertEqual(result['worst_frames'][0]['frame'], 1)


if __name__ == '__main__':
    unittest.main()

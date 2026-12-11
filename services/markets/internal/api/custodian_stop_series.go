package api

import (
	"context"
	"fmt"
	"math/big"

	"github.com/numofx/matching-backend/internal/futures"
)

// readerStopSeries is stopSeries on the venue's own series readers (newFutureSeriesReaders): the book market's
// series from the book (bookDepthService.seriesOf), then that series' reader. A series without a reader (one not in
// the registry) cannot be read: its stops stay armed and are logged, never fired blind.
type readerStopSeries struct {
	depth   *bookDepthService
	readers map[string]*futures.Reader
}

func newReaderStopSeries(depth *bookDepthService, readers map[string]*futures.Reader) stopSeries {
	if depth == nil || len(readers) == 0 {
		return nil
	}
	return readerStopSeries{depth: depth, readers: readers}
}

func (r readerStopSeries) reader(ctx context.Context, at bookMarket) (*futures.Reader, error) {
	series, err := r.depth.seriesOf(ctx, at)
	if err != nil {
		return nil, err
	}
	reader := r.readers[series]
	if reader == nil {
		return nil, fmt.Errorf("no reader for series %s (book %s market %d)", series, at.book, at.market)
	}
	return reader, nil
}

func (r readerStopSeries) position(ctx context.Context, at bookMarket, account *big.Int) (*big.Int, error) {
	reader, err := r.reader(ctx, at)
	if err != nil {
		return nil, err
	}
	return reader.Position(ctx, account)
}

// reference is the index (the fill band's centre) or the mark, in the series' price unit: quote per base, 1e18, the
// unit the book quotes in. A stale index is an error (futures.ErrIndexStale): nothing could fill against it anyway.
func (r readerStopSeries) reference(ctx context.Context, at bookMarket, source string) (*big.Int, error) {
	reader, err := r.reader(ctx, at)
	if err != nil {
		return nil, err
	}
	switch source {
	case stopTriggerIndex:
		band, err := reader.Band(ctx)
		if err != nil {
			return nil, err
		}
		return band.Index, nil
	case stopTriggerMark:
		contract, err := reader.Contract(ctx)
		if err != nil {
			return nil, err
		}
		return contract.MarkPrice, nil
	}
	return nil, fmt.Errorf("unknown trigger source %q", source)
}

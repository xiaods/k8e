package https

import (
	"context"
	"errors"

	"github.com/gorilla/mux"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"github.com/xiaods/k8e/pkg/daemons/config"
	k8emetrics "github.com/xiaods/k8e/pkg/metrics"
)

// DefaultMetrics is the default instance of a Metrics server
var DefaultMetrics = &MetricsConfig{
	Router: func(context.Context, *config.Node) (*mux.Router, error) {
		return nil, errors.New("not implemented")
	},
}

// MetricsConfig holds fields for the metrics listener
type MetricsConfig struct {
	// Router will be called to the metrics API handler to an existing router.
	Router RouterFunc
}

// Start starts binds the metrics API to an existing HTTP router.
func (c *MetricsConfig) Start(ctx context.Context, nodeConfig *config.Node) error {
	mRouter, err := c.Router(ctx, nodeConfig)
	if err != nil {
		return err
	}
	mRouter.Handle("/metrics", promhttp.HandlerFor(k8emetrics.DefaultGatherer, promhttp.HandlerOpts{}))
	return nil
}

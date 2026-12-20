//! Standalone reliability checks for the AMD Local AI service contract.
//! CI/test layer only; it does not launch or sit in the inference path.

use std::time::Duration;
use tokio::time::{timeout, Instant};

pub async fn with_timeout<F, T>(
    limit: Duration,
    operation: F,
) -> Result<T, tokio::time::error::Elapsed>
where
    F: std::future::Future<Output = T>,
{
    timeout(limit, operation).await
}

pub fn retry_is_safe(method: &str) -> bool {
    matches!(
        method.to_ascii_uppercase().as_str(),
        "GET" | "HEAD" | "PUT" | "DELETE" | "OPTIONS" | "TRACE"
    )
}

/// Calculate capped exponential backoff with caller-supplied jitter in [0.0, 1.0].
/// Supplying jitter separately keeps the policy deterministic and easy to test.
pub fn retry_delay(
    attempt: u32,
    base: Duration,
    maximum: Duration,
    jitter_fraction: f64,
) -> Duration {
    let exponent = attempt.min(31);
    let factor = 1_u32 << exponent;
    let raw = base.saturating_mul(factor).min(maximum);
    let jitter = jitter_fraction.clamp(0.0, 1.0);
    let adjusted = raw.mul_f64(1.0 + jitter);
    adjusted.min(maximum)
}

pub fn body_within_limit(actual_bytes: usize, maximum_bytes: usize) -> bool {
    actual_bytes <= maximum_bytes
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BreakerState {
    Closed,
    Open,
}

#[derive(Debug)]
pub struct CircuitBreaker {
    failure_threshold: u32,
    failures: u32,
    reopen_after: Duration,
    open_until: Option<Instant>,
}

impl CircuitBreaker {
    pub fn new(failure_threshold: u32, reopen_after: Duration) -> Self {
        Self {
            failure_threshold: failure_threshold.max(1),
            failures: 0,
            reopen_after,
            open_until: None,
        }
    }

    pub fn state(&self, now: Instant) -> BreakerState {
        if self.open_until.is_some_and(|until| now < until) {
            BreakerState::Open
        } else {
            BreakerState::Closed
        }
    }

    pub fn permits_request(&self, now: Instant) -> bool {
        self.state(now) == BreakerState::Closed
    }

    pub fn record_success(&mut self) {
        self.failures = 0;
        self.open_until = None;
    }

    pub fn record_failure(&mut self, now: Instant) {
        self.failures = self.failures.saturating_add(1);
        if self.failures >= self.failure_threshold {
            self.open_until = Some(now + self.reopen_after);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::sync::mpsc;
    use tokio_util::sync::CancellationToken;
    use tower::{limit::ConcurrencyLimitLayer, service_fn, ServiceBuilder, ServiceExt};

    #[tokio::test(start_paused = true)]
    async fn operation_times_out() {
        let task = async {
            tokio::time::sleep(Duration::from_secs(30)).await;
            7
        };
        assert!(with_timeout(Duration::from_secs(2), task).await.is_err());
    }

    #[test]
    fn retries_only_idempotent_methods() {
        for method in ["GET", "HEAD", "PUT", "DELETE", "OPTIONS", "TRACE"] {
            assert!(retry_is_safe(method));
        }
        for method in ["POST", "PATCH", "CONNECT"] {
            assert!(!retry_is_safe(method));
        }
    }

    #[test]
    fn exponential_backoff_is_capped_and_jittered() {
        let base = Duration::from_millis(100);
        let maximum = Duration::from_secs(1);
        assert_eq!(retry_delay(0, base, maximum, 0.0), base);
        assert_eq!(
            retry_delay(1, base, maximum, 0.5),
            Duration::from_millis(300)
        );
        assert_eq!(retry_delay(20, base, maximum, 0.0), maximum);
        assert_eq!(
            retry_delay(0, base, maximum, 10.0),
            Duration::from_millis(200)
        );
    }

    #[test]
    fn request_body_limit_is_enforced() {
        assert!(body_within_limit(1024, 1024));
        assert!(!body_within_limit(1025, 1024));
    }

    #[tokio::test(start_paused = true)]
    async fn breaker_opens_and_recovers_after_cooldown() {
        let now = Instant::now();
        let mut breaker = CircuitBreaker::new(2, Duration::from_secs(5));
        assert!(breaker.permits_request(now));
        breaker.record_failure(now);
        breaker.record_failure(now);
        assert!(!breaker.permits_request(now));
        assert!(breaker.permits_request(now + Duration::from_secs(6)));
        breaker.record_success();
        assert_eq!(
            breaker.state(now + Duration::from_secs(6)),
            BreakerState::Closed
        );
    }

    #[tokio::test]
    async fn bounded_channel_applies_backpressure() {
        let (tx, mut rx) = mpsc::channel::<u8>(1);
        tx.send(1).await.expect("first item fits");
        assert!(tx.try_send(2).is_err());
        assert_eq!(rx.recv().await, Some(1));
        tx.try_send(2).expect("capacity is available after receive");
    }

    #[tokio::test]
    async fn cancellation_token_signals_shutdown() {
        let token = CancellationToken::new();
        let child = token.child_token();
        token.cancel();
        assert!(child.is_cancelled());
    }

    #[tokio::test]
    async fn tower_service_limit_layer_serves_requests() {
        let service = ServiceBuilder::new()
            .layer(ConcurrencyLimitLayer::new(1))
            .service(service_fn(|value: u8| async move {
                Ok::<u8, std::convert::Infallible>(value)
            }));
        assert_eq!(service.oneshot(9).await.expect("request succeeds"), 9);
    }
}

/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package v1alpha1_test

import (
	"testing"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

func TestServiceReadyConditionType(t *testing.T) {
	tests := []struct {
		blueprint string
		want      string
	}{
		{"auth", "AuthServiceReady"},
		{"video-calls", "VideoCallsServiceReady"},
		{"realtime-gateway", "RealtimeGatewayServiceReady"},
		{"redis.cache", "RedisCacheServiceReady"},
		{"2fa-login", "2faLoginServiceReady"},
		{"a--b", "ABServiceReady"},
		{"auth.", "AuthServiceReady"},
		{"", "ServiceReady"},
	}
	for _, tt := range tests {
		t.Run(tt.blueprint, func(t *testing.T) {
			if got := tlmv1alpha1.ServiceReadyConditionType(tt.blueprint); got != tt.want {
				t.Errorf("ServiceReadyConditionType(%q) = %q, want %q", tt.blueprint, got, tt.want)
			}
		})
	}
}

// The naming rule maps distinct blueprint names to one condition type. This test
// documents the collision; whether the milestone 7 webhook rejects it is still open.
func TestServiceReadyConditionType_CollisionVideoCallsDashVsDot(t *testing.T) {
	const want = "VideoCallsServiceReady"
	for _, blueprint := range []string{"video-calls", "video.calls"} {
		if got := tlmv1alpha1.ServiceReadyConditionType(blueprint); got != want {
			t.Errorf("ServiceReadyConditionType(%q) = %q, want %q", blueprint, got, want)
		}
	}
}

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

package ingress

import (
	"testing"

	. "github.com/onsi/gomega"
)

func TestObserved(t *testing.T) {
	g := NewWithT(t)
	current := entry("parentRef", gw.Namespace, gw.Name, c(condAccepted, statusTrue, "", 2))
	older := entry("parentRef", gw.Namespace, gw.Name, c(condAccepted, statusTrue, "", 1))
	other := entry("parentRef", gw.Namespace, "elsewhere", c(condAccepted, statusTrue, "", 2))

	g.Expect(RouteObserved(withStatus("HTTPRoute", alpha, 2, "parents", current), gw)).To(BeTrue())
	g.Expect(RouteObserved(withStatus("HTTPRoute", alpha, 2, "parents", older), gw)).To(BeFalse())
	g.Expect(RouteObserved(withStatus("HTTPRoute", alpha, 2, "parents", other), gw)).To(BeFalse())
	g.Expect(RouteObserved(withStatus("HTTPRoute", alpha, 2, "parents"), gw)).To(BeFalse())

	anc := entry("ancestorRef", gw.Namespace, gw.Name, c(condAccepted, statusTrue, "", 3))
	g.Expect(PolicyObserved(withStatus("BackendTLSPolicy", "alpha", 3, "ancestors", anc), gw)).To(BeTrue())
	g.Expect(PolicyObserved(withStatus("BackendTLSPolicy", "alpha", 4, "ancestors", anc), gw)).To(BeFalse())
}

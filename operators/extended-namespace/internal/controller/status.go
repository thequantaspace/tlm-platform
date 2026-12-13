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

package controller

import (
	"fmt"
	"slices"
	"strings"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// readyCondition builds the Ready condition from the observed namespace phase and Certificates.
// Precedence: namespace not Active, then certificates not Ready, then Ready.
func readyCondition(generation int64, phase corev1.NamespacePhase, services []string, certs []unstructured.Unstructured) metav1.Condition {
	if phase != corev1.NamespaceActive {
		return notReady(generation, tlmv1alpha1.ExtendedNamespaceReasonNamespaceNotReady,
			fmt.Sprintf("namespace phase is %q, want %q", phase, corev1.NamespaceActive))
	}
	if missing := certificatesNotReady(services, certs); len(missing) > 0 {
		return notReady(generation, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady,
			"certificates not ready: "+strings.Join(missing, ", "))
	}
	return metav1.Condition{
		Type:               tlmv1alpha1.ExtendedNamespaceConditionReady,
		Status:             metav1.ConditionTrue,
		Reason:             tlmv1alpha1.ExtendedNamespaceReasonReady,
		Message:            "namespace and prerequisites are ready",
		ObservedGeneration: generation,
	}
}

func notReady(generation int64, reason, message string) metav1.Condition {
	return metav1.Condition{
		Type:               tlmv1alpha1.ExtendedNamespaceConditionReady,
		Status:             metav1.ConditionFalse,
		Reason:             reason,
		Message:            message,
		ObservedGeneration: generation,
	}
}

// certificatesNotReady returns the sorted names of services without a Ready Certificate.
func certificatesNotReady(services []string, certs []unstructured.Unstructured) []string {
	ready := make(map[string]bool, len(certs))
	for i := range certs {
		ready[certs[i].GetName()] = certificateReady(&certs[i])
	}
	var missing []string
	for _, svc := range services {
		if !ready[svc] {
			missing = append(missing, svc)
		}
	}
	slices.Sort(missing)
	return missing
}

// certificateReady reports whether the Ready condition is True for the current generation.
func certificateReady(cert *unstructured.Unstructured) bool {
	conditions, _, _ := unstructured.NestedSlice(cert.Object, "status", "conditions")
	for _, c := range conditions {
		cond, ok := c.(map[string]any)
		if !ok || cond["type"] != "Ready" {
			continue
		}
		observed, _, _ := unstructured.NestedInt64(cond, "observedGeneration")
		return cond["status"] == "True" && observed == cert.GetGeneration()
	}
	return false
}

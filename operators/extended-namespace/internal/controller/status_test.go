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
	"testing"

	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

func cert(name string, generation, observed int64, status string) unstructured.Unstructured {
	u := unstructured.Unstructured{Object: map[string]any{
		statusKey: map[string]any{"conditions": []any{map[string]any{
			"type": "Ready", statusKey: status, "observedGeneration": observed,
		}}},
	}}
	u.SetName(name)
	u.SetGeneration(generation)
	return u
}

func TestReadyCondition(t *testing.T) {
	noConditions := unstructured.Unstructured{}
	noConditions.SetName("b")

	tests := []struct {
		name     string
		phase    corev1.NamespacePhase
		services []string
		certs    []unstructured.Unstructured
		status   metav1.ConditionStatus
		reason   string
		message  string
	}{
		{"namespace terminating wins over certificates", corev1.NamespaceTerminating, []string{"a"}, nil,
			metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonNamespaceNotReady, "Terminating"},
		{"no services and active namespace is ready", corev1.NamespaceActive, nil, nil,
			metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady, ""},
		{"all certificates ready", corev1.NamespaceActive, []string{"a", "b"},
			[]unstructured.Unstructured{cert("a", 1, 1, "True"), cert("b", 2, 2, "True")},
			metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady, ""},
		{"missing certificate", corev1.NamespaceActive, []string{"a"}, nil,
			metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady, "a"},
		{"certificate without conditions", corev1.NamespaceActive, []string{"b"}, []unstructured.Unstructured{noConditions},
			metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady, "b"},
		{"certificate Ready=False", corev1.NamespaceActive, []string{"a"}, []unstructured.Unstructured{cert("a", 1, 1, "False")},
			metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady, "a"},
		{"stale observedGeneration", corev1.NamespaceActive, []string{"a"}, []unstructured.Unstructured{cert("a", 2, 1, "True")},
			metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady, "a"},
		{"names are sorted", corev1.NamespaceActive, []string{"z", "m", "a"}, nil,
			metav1.ConditionFalse, tlmv1alpha1.ExtendedNamespaceReasonCertificatesNotReady, "a, m, z"},
		{"certificate of a dropped service is ignored", corev1.NamespaceActive, []string{"a"},
			[]unstructured.Unstructured{cert("a", 1, 1, "True"), cert("gone", 1, 1, "False")},
			metav1.ConditionTrue, tlmv1alpha1.ExtendedNamespaceReasonReady, ""},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			g := NewWithT(t)
			got := readyCondition(7, tc.phase, tc.services, tc.certs)
			g.Expect(got.Type).To(Equal(tlmv1alpha1.ExtendedNamespaceConditionReady))
			g.Expect(got.Status).To(Equal(tc.status))
			g.Expect(got.Reason).To(Equal(tc.reason))
			g.Expect(got.Message).To(ContainSubstring(tc.message))
			g.Expect(got.ObservedGeneration).To(Equal(int64(7)))
		})
	}
}

func TestTerminatingCondition(t *testing.T) {
	cond := func(t corev1.NamespaceConditionType, status corev1.ConditionStatus, msg string) corev1.NamespaceCondition {
		return corev1.NamespaceCondition{Type: t, Status: status, Message: msg}
	}
	now := metav1.Now()
	deleting := func(conds ...corev1.NamespaceCondition) *corev1.Namespace {
		return &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{DeletionTimestamp: &now}, Status: corev1.NamespaceStatus{Conditions: conds}}
	}
	tests := []struct {
		name string
		ns   *corev1.Namespace
		want string
	}{
		{"gone", nil, "namespace tenant-acme is gone"},
		{"not ours", &corev1.Namespace{}, "namespace tenant-acme is not controlled by this ExtendedNamespace"},
		{"not deleted yet", &corev1.Namespace{}, "namespace tenant-acme is not deleted yet"},
		{"terminating with no condition", deleting(), "namespace tenant-acme is terminating"},
		{"True deletion conditions in a fixed order, False and unrelated ones left out", deleting(
			cond(corev1.NamespaceFinalizersRemaining, corev1.ConditionTrue, "finalizers remain"),
			cond(corev1.NamespaceDeletionDiscoveryFailure, corev1.ConditionFalse, "all discovered"),
			cond("Other", corev1.ConditionTrue, "unrelated"),
			cond(corev1.NamespaceContentRemaining, corev1.ConditionTrue, "content remains"),
		), "namespace tenant-acme is terminating: finalizers remain; content remains"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got := terminatingCondition(3, "tenant-acme", tt.ns, tt.name != "not ours")
			g.Expect(got.Type).To(Equal(tlmv1alpha1.ExtendedNamespaceConditionReady))
			g.Expect(got.Status).To(Equal(metav1.ConditionFalse))
			g.Expect(got.Reason).To(Equal(tlmv1alpha1.ExtendedNamespaceReasonTerminating))
			g.Expect(got.ObservedGeneration).To(Equal(int64(3)))
			g.Expect(got.Message).To(Equal(tt.want))
		})
	}

	t.Run("caps the message at 1024 characters", func(t *testing.T) {
		long := make([]byte, 2000)
		for i := range long {
			long[i] = 'x'
		}
		got := terminatingCondition(1, "tenant-acme", deleting(cond(corev1.NamespaceContentRemaining, corev1.ConditionTrue, string(long))), true)
		NewWithT(t).Expect(got.Message).To(HaveLen(maxTerminatingMessage))
	})

	t.Run("keeps the blocking finalizer's name when long content messages hit the cap", func(t *testing.T) {
		long := make([]byte, 2000)
		for i := range long {
			long[i] = 'x'
		}
		blocking := "Some content in the namespace has finalizers remaining: example.test/stuck in 1 resource instances"
		got := terminatingCondition(1, "tenant-acme", deleting(
			cond(corev1.NamespaceContentRemaining, corev1.ConditionTrue, string(long)),
			cond(corev1.NamespaceFinalizersRemaining, corev1.ConditionTrue, blocking),
		), true)
		g := NewWithT(t)
		g.Expect(got.Message).To(HaveLen(maxTerminatingMessage))
		g.Expect(got.Message).To(ContainSubstring("example.test/stuck"))
	})
}

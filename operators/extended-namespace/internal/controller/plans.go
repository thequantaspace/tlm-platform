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

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// planSizing is the ResourceQuota and LimitRange content of one plan.
type planSizing struct {
	quota          corev1.ResourceList
	defaultRequest corev1.ResourceList
	defaultLimit   corev1.ResourceList
	max            corev1.ResourceList
}

func resources(cpu, memory string) corev1.ResourceList {
	return corev1.ResourceList{
		corev1.ResourceCPU:    resource.MustParse(cpu),
		corev1.ResourceMemory: resource.MustParse(memory),
	}
}

// planTable holds the sizes of ADR 0001 decisions 21 and 29. A new plan is a new row.
var planTable = map[tlmv1alpha1.Plan]planSizing{
	tlmv1alpha1.PlanFree: {
		quota: corev1.ResourceList{
			corev1.ResourceRequestsCPU:            resource.MustParse("1"),
			corev1.ResourceRequestsMemory:         resource.MustParse("1536Mi"),
			corev1.ResourceLimitsCPU:              resource.MustParse("3"),
			corev1.ResourceLimitsMemory:           resource.MustParse("3Gi"),
			corev1.ResourcePods:                   resource.MustParse("16"),
			corev1.ResourcePersistentVolumeClaims: resource.MustParse("1"),
			corev1.ResourceRequestsStorage:        resource.MustParse("2560Mi"),
			corev1.ResourceServicesLoadBalancers:  resource.MustParse("0"),
			corev1.ResourceServicesNodePorts:      resource.MustParse("0"),
		},
		defaultRequest: resources("25m", "32Mi"),
		defaultLimit:   resources("250m", "128Mi"),
		max:            resources("500m", "512Mi"),
	},
	tlmv1alpha1.PlanSubscription: {
		quota: corev1.ResourceList{
			corev1.ResourceRequestsCPU:            resource.MustParse("2"),
			corev1.ResourceRequestsMemory:         resource.MustParse("4Gi"),
			corev1.ResourceLimitsCPU:              resource.MustParse("6"),
			corev1.ResourceLimitsMemory:           resource.MustParse("8Gi"),
			corev1.ResourcePods:                   resource.MustParse("30"),
			corev1.ResourcePersistentVolumeClaims: resource.MustParse("3"),
			corev1.ResourceRequestsStorage:        resource.MustParse("10Gi"),
			corev1.ResourceServicesLoadBalancers:  resource.MustParse("0"),
			corev1.ResourceServicesNodePorts:      resource.MustParse("0"),
		},
		defaultRequest: resources("50m", "64Mi"),
		defaultLimit:   resources("500m", "256Mi"),
		max:            resources("1", "1Gi"),
	},
}

func sizingFor(plan tlmv1alpha1.Plan) (planSizing, error) {
	s, ok := planTable[plan]
	if !ok {
		return planSizing{}, fmt.Errorf("no quota sizing for plan %q", plan)
	}
	return s, nil
}

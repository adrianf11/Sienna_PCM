#  Notice
#  2025. Adrian Freiburg. Derived from the Sienna framework developed by the  NREL team. This work is shared for research and educational use.
#  Attribution appreciated, warranty non-existent, caffeine essential.


using PowerSystems
using PowerSimulations
using PowerAnalytics
using PowerAnalytics: get_generation_data, make_fuel_dictionary, categorize_data, combine_categories
using PowerGraphics
using StorageSystemsSimulations
using InfrastructureSystems
using ArgParse, JSON, Dates, Plots, Printf, CSV, DataFramesMeta
using DataFrames
using Base.Filesystem
using PowerNetworkMatrices
using Gurobi, HiGHS


include("./data_handling.jl")   
include("./forecasting.jl")   
include("./plotting.jl")      


function load_config(config_path::String)
    if isfile(config_path)
        return JSON.parsefile(config_path)
    else
        error("Config file '$config_path' not found.")
    end
end


function parse_commandline()
    s = ArgParseSettings()
    @add_arg_table! s begin
        "--config"
            help = "Path to config.json"
            default = joinpath(@__DIR__, "config.json")
    end
    return parse_args(s)
end


function build_system()
    global buses, loads = bus_handling(Bus_data_df)
    lines = line_handling(Line_data_df)
    renewables, thermals = generator_handling(Generator_data_df)
    batteries = storage_handling(Storage_data_df, buses)

    sys = System(100; frequency = 50.0)
    foreach(x -> add_component!(sys, x), vcat(buses, loads, lines, renewables, thermals, batteries))

    println("\n--- Base system built ---")
    println(sys)
    println("----------------------------------------------------\n")
    return sys
end


function add_forecasts!(sys, config)
    println("\n--- Attaching stitched forecasts ---")
    sys = create_system_with_stitched_window_forecasts(sys, config)  
    println("\n--- Forecasts attached successfully ---")
    println("----------------------------------------------------\n")
    return sys
end


function template_uc_ptdf(; kwargs...)
    network = get(kwargs, :network, PTDFPowerModel)
    template = ProblemTemplate(network)
    for model in get(kwargs, :devices, PowerSimulations._default_devices_uc())
        set_device_model!(template, model)
    end
    for model in get(kwargs, :services, PowerSimulations._default_services())
        set_service_model!(template, model)
    end
    return template
end

function run_pcm(sys, config)
    println("\n--- Preparing PCM simulation ---")

    # selecting the network model
    if config["network_model"] == "CopperPlate"
        template = template_unit_commitment(; network = NetworkModel(CopperPlatePowerModel; use_slacks=config["use_slacks"]))

    elseif config["network_model"] == "PTDF"
        template = template_unit_commitment(; network = NetworkModel(PTDFPowerModel; use_slacks=config["use_slacks"]))

    else
        error("Unsupported network model: $(config["network_model"])")
    end

    # adding storage device model, not included in templates by default
    storage_model = DeviceModel(
        EnergyReservoirStorage,
        StorageDispatchWithReserves;
        attributes=Dict(
            "reservation" => false,
            "energy_target" => false,
            "cycling_limits" => false,
            "regularization" => true,
        ),
    )

    set_device_model!(template, storage_model)
    set_device_model!(template, DeviceModel(ThermalStandard, ThermalStandardUnitCommitment))


    # selecting solver to be used
    solver = if config["solver_name"] == "HiGHS"
        optimizer_with_attributes(HiGHS.Optimizer, "mip_rel_gap" => config["mipgap"])
    elseif config["solver_name"] == "Gurobi"
        
        optimizer_with_attributes(Gurobi.Optimizer, "MIPGap" => config["mipgap"])
    else
        error("Unknown solver: $(config["solver_name"])")
    end

    # and then the decision model 
    models = SimulationModels(
        decision_models = [
            DecisionModel(template, sys; optimizer=solver, name="UC")
        ],
    )

    # building the simulation 
    DA_sequence = SimulationSequence(; models=models, ini_cond_chronology=InterProblemChronology())

    sim = Simulation(;
        name=config["sim_output_name"],
        steps=config["simulation_length"],
        models=models,
        sequence=DA_sequence,
        simulation_folder="simulation_results",
        initial_time=DateTime(config["start_date"]["year"], config["start_date"]["month"], config["start_date"]["day"]),
    )

    println("--- Building simulation... ---")
    build!(sim; recorders=[:simulation, :storage])

    println("--- Executing simulation... ---")
    execute!(sim)
    println("--- Simulation executed successfully! ---\n")

    return SimulationResults(sim)
end


function analyze_and_plot(results, sys, config)

    uc_results = get_decision_problem_results(results, "UC")
    set_system!(uc_results, sys)   

    plots_dir = "plots"
    mkpath(plots_dir)

    # dealing with slack
    try
        slack_vars = read_realized_variables(uc_results, ["SystemBalanceSlackUp__System", "SystemBalanceSlackDown__System"])
        println("\n=== Slack Usage Summary ===")
        if !isempty(slack_vars)
            for (name, df) in slack_vars
                total_slack = sum(sum(eachcol(Matrix(df[:, 2:end]))))
                println(rpad(name, 25), ": ", total_slack, " MWh")
            end
        else
            println("No slack variables recorded.")
        end
    catch
        println("\n=== Slack Usage Summary ===")
        println("No slack variables recorded (variables not present)\n")
    end
    println("\n")
    
    # cost summary
    total_cost, cost_by_unit, cost_by_fuel = compute_costs_with_fuels_and_energy(uc_results, sys)

    println("\n=== Cost Summary ===")
    println("Total system cost: $(round(total_cost, digits=2))\n")
    println("--- By unit ---")
    display(cost_by_unit)
 

    # plotting results
    plt = custom_stack_plot(uc_results; sys_file=config["model_file"], total_cost=total_cost, save_path="plots/Generation_Plot.png")

    existing_plots = Glob.glob(joinpath(plots_dir, "Generation_Plot_*.png"))

    function extract_plot_index(path)
        m = match(r"Generation_Plot_(\d+)\.png", basename(path))
        return isnothing(m) ? -1 : parse(Int, m.captures[1])
    end

    plot_indices    = [extract_plot_index(path) for path in existing_plots]
    next_plot_index = isempty(plot_indices) ? 0 : maximum(plot_indices) + 1

    plot_filename = @sprintf("Generation_Plot_%d.png", next_plot_index)

    savefig(plt, joinpath(plots_dir, plot_filename))
    println("Plot saved as: $(joinpath(plots_dir, plot_filename))\n")

end


function main()
    args = parse_commandline()
    
    config = load_config(args["config"])

    sys = build_system()
    sys = add_forecasts!(sys, config)

    results = run_pcm(sys, config)
    analyze_and_plot(results, sys, config)

    # final snapshot output for debugging
    mkpath("output_systems")
    PowerSystems.to_json(sys, "output_systems/final_system.json"; force=true)
    println("\n--- Final system saved to output_systems/final_system.json ---\n")
    println("============================================================\n")
end

println("--- Loading System ---\n")
main()
